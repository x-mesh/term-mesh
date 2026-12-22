use git2::Repository;
use serde::{Deserialize, Serialize};
use std::io::Write;
use std::path::Path;

use uuid::Uuid;

/// Append a timestamped line to ~/.term-mesh/logs/worktree.log.
/// Best-effort — never panics or propagates errors.
fn wt_log(msg: &str) {
    let Some(home) = dirs::home_dir() else { return };
    let log_dir = home.join(".term-mesh").join("logs");
    let _ = std::fs::create_dir_all(&log_dir);
    let log_path = log_dir.join("worktree.log");
    if let Ok(mut f) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&log_path)
    {
        let d = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default();
        let total_s = d.as_secs();
        let ms = d.subsec_millis();
        // UTC breakdown without external crate
        let s = (total_s % 60) as u32;
        let m = ((total_s / 60) % 60) as u32;
        let h = ((total_s / 3600) % 24) as u32;
        let _ = writeln!(f, "[{h:02}:{m:02}:{s:02}.{ms:03}Z] {msg}");
    }
}

fn branches_in_use_by_gitdir(gitdir: &Path) -> Result<Vec<String>, String> {
    let mut branches = Vec::new();
    for file in [
        "HEAD",
        "rebase-merge/head-name",
        "rebase-apply/head-name",
        "BISECT_START",
    ] {
        let path = gitdir.join(file);
        let value = match std::fs::read_to_string(&path) {
            Ok(value) => value,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => continue,
            Err(error) => return Err(format!("cannot read '{}': {error}", path.display())),
        };
        let value = value.trim();
        let branch = value
            .strip_prefix("ref: refs/heads/")
            .or_else(|| value.strip_prefix("refs/heads/"));
        if let Some(branch) = branch {
            branches.push(branch.to_owned());
        } else if file == "BISECT_START" && !value.is_empty() {
            branches.push(value.to_owned());
        }
    }
    Ok(branches)
}

fn worktree_metadata_branch(repo: &Repository, name: &str) -> Option<String> {
    branches_in_use_by_gitdir(&repo.path().join("worktrees").join(name))
        .ok()?
        .into_iter()
        .next()
}

fn resolve_ref_path_conflicts(
    repo: &Repository,
    branch_name: &str,
    renamed: &mut Vec<(String, String)>,
) -> Result<(), String> {
    let branch_names = repo
        .branches(Some(git2::BranchType::Local))
        .map_err(|e| format!("cannot enumerate local branches: {e}"))?
        .map(|branch| {
            let (branch, _) = branch.map_err(|e| format!("cannot inspect local branch: {e}"))?;
            branch
                .name()
                .map_err(|e| format!("cannot read local branch name: {e}"))?
                .map(str::to_owned)
                .ok_or_else(|| "cannot read non-UTF-8 local branch name".to_owned())
        })
        .collect::<Result<Vec<_>, _>>()?;

    if let Some(descendant) = branch_names
        .iter()
        .find(|name| name.starts_with(&format!("{branch_name}/")))
    {
        return Err(format!(
            "branch path conflict: existing per-agent instance branch '{descendant}' blocks '{branch_name}'"
        ));
    }

    let main_head = match repo.head() {
        Ok(head) => head.shorthand().map(str::to_owned),
        Err(error)
            if matches!(
                error.code(),
                git2::ErrorCode::UnbornBranch | git2::ErrorCode::NotFound
            ) =>
        {
            None
        }
        Err(error) => return Err(format!("cannot inspect main repository HEAD: {error}")),
    };
    let main_in_use = branches_in_use_by_gitdir(repo.path())?;
    for ancestor in branch_names
        .iter()
        .filter(|name| branch_name.starts_with(&format!("{name}/")))
    {
        if main_head.as_deref() == Some(ancestor) || main_in_use.iter().any(|name| name == ancestor)
        {
            return Err(format!(
                "branch path conflict: legacy branch '{ancestor}' (checked out at '{}') blocks '{branch_name}'; finish or remove that worktree, or rename the branch",
                repo.workdir().unwrap_or_else(|| repo.path()).display()
            ));
        }

        for worktree_name in repo
            .worktrees()
            .map_err(|e| format!("cannot enumerate linked worktrees: {e}"))?
            .iter()
        {
            let worktree_name = worktree_name
                .ok_or_else(|| "cannot read non-UTF-8 linked worktree name".to_owned())?;
            let worktree = repo
                .find_worktree(worktree_name)
                .map_err(|e| format!("cannot inspect worktree '{worktree_name}': {e}"))?;
            let worktree_path = worktree.path().to_path_buf();
            let checked_out_branch =
                Repository::open(&worktree_path)
                    .ok()
                    .and_then(|worktree_repo| {
                        worktree_repo
                            .head()
                            .ok()
                            .and_then(|head| head.shorthand().map(str::to_owned))
                    });
            let gitdir_in_use =
                branches_in_use_by_gitdir(&repo.path().join("worktrees").join(worktree_name))?;
            if checked_out_branch.as_deref() == Some(ancestor)
                || gitdir_in_use.iter().any(|name| name == ancestor)
            {
                return Err(format!(
                        "branch path conflict: legacy branch '{ancestor}' (checked out at '{}') blocks '{branch_name}'; finish or remove that worktree, or rename the branch",
                        worktree_path.display()
                    ));
            }
        }

        let mut legacy_branch = repo
            .find_branch(ancestor, git2::BranchType::Local)
            .map_err(|e| format!("cannot find legacy branch '{ancestor}': {e}"))?;
        let short_sha = legacy_branch
            .get()
            .target()
            .ok_or_else(|| format!("legacy branch '{ancestor}' has no direct target"))?
            .to_string()[..7]
            .to_owned();
        let legacy_base = format!("{ancestor}-legacy-{short_sha}");
        let mut legacy_name = legacy_base.clone();
        let mut suffix = 2;
        while repo
            .find_branch(&legacy_name, git2::BranchType::Local)
            .is_ok()
        {
            legacy_name = format!("{legacy_base}-{suffix}");
            suffix += 1;
        }
        legacy_branch.rename(&legacy_name, false).map_err(|e| {
            format!("cannot rename legacy branch '{ancestor}' to '{legacy_name}': {e}")
        })?;
        renamed.push((ancestor.clone(), legacy_name.clone()));
        let message = format!(
            "renamed legacy branch '{ancestor}' to '{legacy_name}' before creating '{branch_name}'"
        );
        wt_log(&message);
        tracing::info!("{message}");
    }

    Ok(())
}

#[derive(Debug, Deserialize)]
pub struct CreateParams {
    /// Path to the source git repository
    pub repo_path: String,
    /// Optional custom branch name (defaults to generated UUID-based name)
    pub branch: Option<String>,
    /// Optional base directory for worktree placement.
    /// Worktree is created at `{base_dir}/{repo_name}/term-mesh_wt_{uuid}`.
    /// Defaults to `~/.term-mesh/worktrees/{repo_name}/`.
    pub base_dir: Option<String>,
    /// Optional base ref (branch/tag/commit) to branch from.
    /// Defaults to HEAD if not specified.
    pub base_ref: Option<String>,
}

#[derive(Debug, Serialize)]
pub struct WorktreeInfo {
    pub name: String,
    pub path: String,
    pub branch: String,
    /// Full SHA the branch was created at. Only `create` knows it; listings
    /// leave it out because the branch may have moved since.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub start_commit: Option<String>,
}

/// Create a new git worktree sandbox for an agent session.
///
/// Worktrees are created at `{base_dir}/{repo_name}/term-mesh_wt_<UUID>`.
/// If `base_dir` is not provided, defaults to `~/.term-mesh/worktrees/{repo_name}/`.
pub fn create(params: serde_json::Value) -> Result<WorktreeInfo, String> {
    let result = create_inner(params);
    if let Err(ref e) = result {
        wt_log(&format!("CREATE FAIL {e}"));
    }
    result
}

fn add_branch_and_worktree(
    repo: &Repository,
    branch_name: &str,
    commit: &git2::Commit<'_>,
    wt_name: &str,
    base_dir: Option<&str>,
    renamed: &mut Vec<(String, String)>,
    created_branch: &mut bool,
    attempted_worktree: &mut bool,
) -> Result<std::path::PathBuf, String> {
    resolve_ref_path_conflicts(repo, branch_name, renamed)?;
    repo.branch(branch_name, commit, false)
        .map_err(|e| format!("cannot create branch '{branch_name}': {e}"))?;
    *created_branch = true;

    // Worktree path: use base_dir if provided, otherwise default to ~/.term-mesh/worktrees/{repo_name}/
    let repo_root = repo.workdir().ok_or("bare repos not supported")?;
    let wt_path = if let Some(base) = base_dir {
        let base_path = std::path::PathBuf::from(base);
        let repo_name = repo_root
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_else(|| "unknown".to_string());
        let target_dir = base_path.join(&repo_name);
        std::fs::create_dir_all(&target_dir)
            .map_err(|e| format!("cannot create worktree base dir: {e}"))?;
        target_dir.join(wt_name)
    } else {
        let home = dirs::home_dir().ok_or("cannot determine home directory")?;
        let default_base = home.join(".term-mesh").join("worktrees");
        let repo_name = repo_root
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_else(|| "unknown".to_string());
        let target_dir = default_base.join(&repo_name);
        std::fs::create_dir_all(&target_dir)
            .map_err(|e| format!("cannot create worktree base dir: {e}"))?;
        target_dir.join(wt_name)
    };

    // Rollback prunes this name with its working tree, so it must never
    // reach a worktree that existed before this call.
    if repo.find_worktree(wt_name).is_ok() {
        return Err(format!("worktree name '{wt_name}' is already in use"));
    }
    *attempted_worktree = true;
    repo.worktree(
        wt_name,
        &wt_path,
        Some(
            git2::WorktreeAddOptions::new().reference(Some(
                &repo
                    .find_branch(branch_name, git2::BranchType::Local)
                    .map_err(|e| format!("branch lookup failed: {e}"))?
                    .into_reference(),
            )),
        ),
    )
    .map_err(|e| format!("cannot create worktree: {e}"))?;
    Ok(wt_path)
}

/// Undo this call's legacy renames after a later create step failed. The new
/// branch and any half-created worktree metadata must go first: the new branch
/// path (`a/b/c`) occupies the directory the original name (`a/b`) needs.
fn rollback_legacy_renames(
    repo: &Repository,
    branch_name: &str,
    wt_name: &str,
    created_branch: bool,
    attempted_worktree: bool,
    renamed: &[(String, String)],
    original_error: String,
) -> String {
    if renamed.is_empty() {
        return original_error;
    }
    let mut failures = Vec::new();
    if let Some(wt) = attempted_worktree
        .then(|| repo.find_worktree(wt_name).ok())
        .flatten()
    {
        let mut flags = git2::WorktreePruneOptions::new();
        flags.valid(true).working_tree(true);
        if let Err(e) = wt.prune(Some(&mut flags)) {
            failures.push(format!("cannot prune partial worktree '{wt_name}': {e}"));
        }
    }
    if created_branch {
        let deleted = repo
            .find_branch(branch_name, git2::BranchType::Local)
            .and_then(|mut branch| branch.delete());
        if let Err(e) = deleted {
            failures.push(format!("cannot delete new branch '{branch_name}': {e}"));
        }
    }
    for (original, legacy) in renamed.iter().rev() {
        let restored = repo
            .find_branch(legacy, git2::BranchType::Local)
            .and_then(|mut branch| branch.rename(original, false).map(|_| ()));
        match restored {
            Ok(()) => {
                let message = format!(
                    "restored legacy branch '{legacy}' to '{original}' after create failure"
                );
                wt_log(&message);
                tracing::info!("{message}");
            }
            Err(e) => failures.push(format!(
                "cannot restore branch '{original}' from '{legacy}': {e}"
            )),
        }
    }
    if failures.is_empty() {
        return original_error;
    }
    let message = format!("{original_error}; rollback failed: {}", failures.join("; "));
    wt_log(&format!("ROLLBACK FAIL {message}"));
    tracing::error!("{message}");
    message
}

fn create_inner(params: serde_json::Value) -> Result<WorktreeInfo, String> {
    let params: CreateParams =
        serde_json::from_value(params).map_err(|e| format!("invalid params: {e}"))?;

    wt_log(&format!(
        "CREATE repo={} branch={} base_ref={} base_dir={}",
        params.repo_path,
        params.branch.as_deref().unwrap_or("(auto)"),
        params.base_ref.as_deref().unwrap_or("HEAD"),
        params.base_dir.as_deref().unwrap_or("(default)"),
    ));

    // Open the repo — if repo_path is itself a worktree, resolve to the main
    // repo. Git does not support nested worktrees, so creating a worktree from
    // a worktree would fail.
    //
    // For a worktree, repo.path() returns `<main>/.git/worktrees/<name>/`.
    // Walking up to the `.git` dir and opening its parent gives us the main repo.
    let repo = {
        let candidate = Repository::open(&params.repo_path)
            .map_err(|e| format!("cannot open repo at {}: {e}", params.repo_path))?;
        if candidate.is_worktree() {
            let git_path = candidate.path(); // e.g. <main>/.git/worktrees/<name>/
                                             // Walk up: worktrees/<name> -> worktrees -> .git -> main repo root
            let main_git_dir = git_path
                .parent() // worktrees/<name>
                .and_then(|p| p.parent()) // worktrees
                .and_then(|p| p.parent()) // .git
                .ok_or_else(|| {
                    format!(
                        "cannot resolve main repo from worktree path: {}",
                        git_path.display()
                    )
                })?;
            tracing::debug!("resolved worktree to main repo: {}", main_git_dir.display());
            Repository::open(main_git_dir)
                .map_err(|e| format!("cannot open main repo at {}: {e}", main_git_dir.display()))?
        } else {
            candidate
        }
    };

    let short_id = &Uuid::new_v4().to_string()[..8];
    let wt_name = format!("term-mesh_wt_{short_id}");

    let branch_name = params
        .branch
        .unwrap_or_else(|| format!("term-mesh/{short_id}"));

    // Resolve base ref (or HEAD) to create the branch from
    let commit = if let Some(ref base) = params.base_ref {
        let obj = repo
            .revparse_single(base)
            .map_err(|e| format!("cannot resolve base ref '{base}': {e}"))?;
        obj.peel_to_commit()
            .map_err(|e| format!("base ref '{base}' is not a commit: {e}"))?
    } else {
        let head = repo
            .head()
            .map_err(|e| format!("cannot resolve HEAD: {e}"))?;
        head.peel_to_commit()
            .map_err(|e| format!("HEAD is not a commit: {e}"))?
    };

    // A valid linked worktree is live ownership, not stale metadata. Another
    // create request must never delete it merely because the checkout is clean.
    // Only a missing/invalid worktree may be pruned and recreated.
    if repo
        .find_branch(&branch_name, git2::BranchType::Local)
        .is_ok()
    {
        let mut pruned_invalid = false;
        if let Ok(wt_names) = repo.worktrees() {
            for existing_wt in wt_names.iter().flatten() {
                if let Ok(wt) = repo.find_worktree(existing_wt) {
                    let wt_path = wt.path().to_path_buf();
                    let checked_out_branch = Repository::open(&wt_path)
                        .ok()
                        .and_then(|wt_repo| {
                            wt_repo
                                .head()
                                .ok()
                                .and_then(|head| head.shorthand().map(str::to_owned))
                        })
                        .or_else(|| worktree_metadata_branch(&repo, existing_wt));
                    if checked_out_branch.as_deref() != Some(&branch_name) {
                        continue;
                    }
                    if wt.validate().is_ok() {
                        let message = format!(
                            "worktree conflict: branch '{branch_name}' is already checked out by '{existing_wt}' at '{}'",
                            wt_path.display()
                        );
                        tracing::warn!("{message}");
                        return Err(message);
                    }
                    // Do not force-prune a worktree that became valid again
                    // between `validate` and this mutation. Libgit2's default
                    // prune options re-check validity and refuse the prune.
                    let mut prune_options = git2::WorktreePruneOptions::new();
                    wt.prune(Some(&mut prune_options))
                        .map_err(|e| {
                            format!(
                                "cannot prune invalid worktree '{existing_wt}' for branch '{branch_name}' at '{}': {e}",
                                wt_path.display()
                        )
                    })?;
                    // The prune and branch deletion are separate libgit2
                    // operations. Confirm that no linked checkout still owns
                    // this branch before deleting it.
                    if repo.find_worktree(existing_wt).is_ok() {
                        return Err(format!(
                            "worktree conflict: branch '{branch_name}' is still owned by '{existing_wt}' at '{}'",
                            wt_path.display()
                        ));
                    }
                    if let Ok(wt_names) = repo.worktrees() {
                        for remaining in wt_names.iter().flatten() {
                            let checked_out_branch =
                                repo.find_worktree(remaining).ok().and_then(|other| {
                                    let other_path = other.path().to_path_buf();
                                    Repository::open(&other_path)
                                        .ok()
                                        .and_then(|wt_repo| {
                                            wt_repo.head().ok().and_then(|head| {
                                                head.shorthand().map(str::to_owned)
                                            })
                                        })
                                        .or_else(|| worktree_metadata_branch(&repo, remaining))
                                });
                            if checked_out_branch.as_deref() == Some(&branch_name) {
                                return Err(format!(
                                    "worktree conflict: branch '{branch_name}' is still checked out by '{remaining}'"
                                ));
                            }
                        }
                    }
                    tracing::info!(
                        "pruned invalid worktree metadata name='{existing_wt}' branch='{branch_name}' path='{}'",
                        wt_path.display()
                    );
                    pruned_invalid = true;
                    break;
                }
            }
        }
        if !pruned_invalid {
            return Err(format!(
                "branch conflict: '{branch_name}' already exists and is not an invalid linked worktree"
            ));
        }
        // Delete only the branch whose invalid metadata was just pruned.
        let mut branch = repo
            .find_branch(&branch_name, git2::BranchType::Local)
            .map_err(|e| format!("cannot find branch '{branch_name}': {e}"))?;
        branch
            .delete()
            .map_err(|e| format!("cannot delete stale branch '{branch_name}': {e}"))?;
        tracing::info!("deleted stale branch '{branch_name}' for re-creation");
    }
    let mut renamed = Vec::new();
    let mut created_branch = false;
    let mut attempted_worktree = false;
    let wt_path = match add_branch_and_worktree(
        &repo,
        &branch_name,
        &commit,
        &wt_name,
        params.base_dir.as_deref(),
        &mut renamed,
        &mut created_branch,
        &mut attempted_worktree,
    ) {
        Ok(path) => path,
        Err(error) => {
            return Err(rollback_legacy_renames(
                &repo,
                &branch_name,
                &wt_name,
                created_branch,
                attempted_worktree,
                &renamed,
                error,
            ));
        }
    };

    let path_str = wt_path.to_string_lossy().into_owned();
    tracing::info!("created worktree {wt_name} at {}", wt_path.display());
    wt_log(&format!(
        "CREATE OK name={wt_name} branch={branch_name} path={path_str}"
    ));

    Ok(WorktreeInfo {
        name: wt_name,
        path: path_str,
        branch: branch_name,
        start_commit: Some(commit.id().to_string()),
    })
}

/// List local branches for a repo.
pub fn list_branches(params: serde_json::Value) -> Result<Vec<String>, String> {
    #[derive(Deserialize)]
    struct ListBranchesParams {
        repo_path: String,
    }

    let params: ListBranchesParams =
        serde_json::from_value(params).map_err(|e| format!("invalid params: {e}"))?;

    let repo = Repository::open(&params.repo_path)
        .map_err(|e| format!("cannot open repo at {}: {e}", params.repo_path))?;

    let branches = repo
        .branches(Some(git2::BranchType::Local))
        .map_err(|e| format!("cannot list branches: {e}"))?;

    let mut result: Vec<String> = branches
        .filter_map(|b| b.ok())
        .filter_map(|(b, _)| b.name().ok().flatten().map(|n| n.to_string()))
        .collect();

    // Sort with main/master first, then alphabetical
    result.sort_by(|a, b| {
        let a_primary = a == "main" || a == "master";
        let b_primary = b == "main" || b == "master";
        match (a_primary, b_primary) {
            (true, false) => std::cmp::Ordering::Less,
            (false, true) => std::cmp::Ordering::Greater,
            _ => a.cmp(b),
        }
    });

    Ok(result)
}

/// Remove a worktree by name.
/// When `force` is false (default), refuses to remove dirty or unpushed worktrees.
pub fn remove(params: serde_json::Value) -> Result<(), String> {
    #[derive(Deserialize)]
    struct RemoveParams {
        repo_path: String,
        name: String,
        #[serde(default)]
        force: bool,
        /// Rollback-only: delete the branch after removing a clean worktree
        /// created by the same provisioning attempt. Existing callers omit it.
        #[serde(default)]
        delete_branch: bool,
    }

    let params: RemoveParams =
        serde_json::from_value(params).map_err(|e| format!("invalid params: {e}"))?;

    wt_log(&format!(
        "REMOVE name={} force={} repo={}",
        params.name, params.force, params.repo_path
    ));

    let repo = Repository::open(&params.repo_path).map_err(|e| format!("cannot open repo: {e}"))?;

    // Find worktree and get its path before pruning
    let wt = repo
        .find_worktree(&params.name)
        .map_err(|e| format!("worktree '{}' not found: {e}", params.name))?;
    let wt_path = wt.path().to_path_buf();
    let wt_branch = worktree_branch(&repo, &params.name);

    // Safety check: refuse to remove dirty/unpushed worktrees unless forced
    if !params.force {
        if let Ok(wt_repo) = Repository::open(&wt_path) {
            if let Ok(statuses) = wt_repo.statuses(Some(
                git2::StatusOptions::new()
                    .include_untracked(true)
                    .recurse_untracked_dirs(true),
            )) {
                if !statuses.is_empty() {
                    return Err(format!(
                        "worktree '{}' has uncommitted changes — use force=true or discard changes first",
                        params.name
                    ));
                }
            }
        }
    }

    wt.prune(Some(
        git2::WorktreePruneOptions::new()
            .working_tree(true)
            .valid(true),
    ))
    .map_err(|e| format!("cannot prune worktree: {e}"))?;

    // Remove the directory using the path from git metadata
    if wt_path.exists() {
        std::fs::remove_dir_all(&wt_path).map_err(|e| format!("cannot remove directory: {e}"))?;
    }
    if params.delete_branch && !wt_branch.is_empty() {
        let mut branch = repo
            .find_branch(&wt_branch, git2::BranchType::Local)
            .map_err(|e| format!("cannot find rollback branch '{wt_branch}': {e}"))?;
        branch
            .delete()
            .map_err(|e| format!("cannot delete rollback branch '{wt_branch}': {e}"))?;
        tracing::info!(
            "deleted rollback branch '{}' after removing worktree '{}'",
            wt_branch,
            params.name
        );
    }

    tracing::info!("removed worktree {} (force={})", params.name, params.force);
    wt_log(&format!("REMOVE OK name={}", params.name));
    Ok(())
}

/// List all term-mesh worktrees for a repo.
pub fn list(params: serde_json::Value) -> Result<Vec<WorktreeInfo>, String> {
    #[derive(Deserialize)]
    struct ListParams {
        repo_path: String,
    }

    let params: ListParams =
        serde_json::from_value(params).map_err(|e| format!("invalid params: {e}"))?;

    let repo = Repository::open(&params.repo_path).map_err(|e| format!("cannot open repo: {e}"))?;

    let names = repo
        .worktrees()
        .map_err(|e| format!("cannot list worktrees: {e}"))?;

    let mut result = Vec::new();
    for name in names.iter().flatten() {
        if !name.starts_with("term-mesh_wt_") {
            continue;
        }
        if let Ok(wt) = repo.find_worktree(name) {
            let path = wt.path().to_string_lossy().into_owned();
            // Try to determine the branch
            let branch = worktree_branch(&repo, name);
            result.push(WorktreeInfo {
                name: name.to_string(),
                path,
                branch,
                start_commit: None,
            });
        }
    }

    Ok(result)
}

fn worktree_branch(repo: &Repository, wt_name: &str) -> String {
    // Get path from git worktree metadata
    let wt_path = match repo.find_worktree(wt_name) {
        Ok(wt) => wt.path().to_path_buf(),
        Err(_) => return "unknown".into(),
    };
    match Repository::open(&wt_path) {
        Ok(wt_repo) => match wt_repo.head() {
            Ok(head) => head.shorthand().unwrap_or("detached").to_string(),
            Err(_) => "unknown".into(),
        },
        Err(_) => "unknown".into(),
    }
}

/// Status of a worktree (dirty / unpushed checks).
#[derive(Debug, Serialize)]
pub struct WorktreeStatus {
    /// true if the worktree has uncommitted changes (modified, staged, or untracked files)
    pub dirty: bool,
    /// true if the worktree has commits not pushed to its upstream
    pub unpushed: bool,
}

/// Check whether a worktree has uncommitted changes or unpushed commits.
pub fn status(params: serde_json::Value) -> Result<WorktreeStatus, String> {
    #[derive(Deserialize)]
    struct StatusParams {
        repo_path: String,
        name: String,
    }

    let params: StatusParams =
        serde_json::from_value(params).map_err(|e| format!("invalid params: {e}"))?;

    let repo = Repository::open(&params.repo_path).map_err(|e| format!("cannot open repo: {e}"))?;

    let wt = repo
        .find_worktree(&params.name)
        .map_err(|e| format!("worktree '{}' not found: {e}", params.name))?;
    let wt_path = wt.path().to_path_buf();

    let wt_repo =
        Repository::open(&wt_path).map_err(|e| format!("cannot open worktree repo: {e}"))?;

    // Check dirty: any modified, staged, or untracked files
    let statuses = wt_repo
        .statuses(Some(
            git2::StatusOptions::new()
                .include_untracked(true)
                .recurse_untracked_dirs(true),
        ))
        .map_err(|e| format!("cannot get status: {e}"))?;
    let dirty = !statuses.is_empty();

    // Check unpushed: commits ahead of upstream
    let unpushed = match wt_repo.head() {
        Ok(head) => {
            if let Some(local_oid) = head.target() {
                // Try to find upstream
                let branch_name = head.shorthand().unwrap_or("HEAD");
                match wt_repo.find_branch(branch_name, git2::BranchType::Local) {
                    Ok(branch) => match branch.upstream() {
                        Ok(upstream) => {
                            if let Some(upstream_oid) = upstream.get().target() {
                                // Count commits local has that upstream doesn't
                                let (ahead, _) = wt_repo
                                    .graph_ahead_behind(local_oid, upstream_oid)
                                    .unwrap_or((0, 0));
                                ahead > 0
                            } else {
                                false
                            }
                        }
                        Err(_) => {
                            // No upstream configured — any commits on the branch count as unpushed
                            true
                        }
                    },
                    Err(_) => false,
                }
            } else {
                false
            }
        }
        Err(_) => false,
    };

    Ok(WorktreeStatus { dirty, unpushed })
}

/// One changed file in a `worktree.diff_summary` response.
#[derive(Debug, Serialize)]
pub struct DiffFileStat {
    pub path: String,
    /// "added" | "modified" | "deleted" | "renamed" | "copied" | "typechange" | "other"
    pub kind: String,
    pub add: usize,
    pub del: usize,
}

/// Mission Control approval-queue diff card. File-level stats only — no
/// patch body (large patches don't belong on the 1500-char socket reply
/// path; "view full diff" is a pane-side `git diff` deep link instead).
#[derive(Debug, Serialize)]
pub struct DiffSummaryResult {
    pub base: String,
    pub branch: String,
    pub ahead: usize,
    pub behind: usize,
    pub dirty: bool,
    pub files: Vec<DiffFileStat>,
    pub total_add: usize,
    pub total_del: usize,
    pub file_count: usize,
}

/// Diff summary for a worktree-isolated task's approval card: what changed on
/// `branch` since it diverged from `base_ref` (merge-base diff, so upstream
/// commits made to `base_ref` after the branch point don't pollute the
/// count), plus ahead/behind and a dirty (uncommitted changes) flag so the
/// approval UI can refuse to finish a worktree with unsaved work.
///
/// `path` is the worktree's own checkout directory (what `tm-agent delegate
/// --worktree` records as `WORKTREE_PATH` / `TeamTask.worktreePath`) — git2
/// opens a worktree checkout directly, no need to go through the main repo.
pub fn diff_summary(params: serde_json::Value) -> Result<DiffSummaryResult, String> {
    #[derive(Deserialize)]
    struct P {
        path: String,
        /// Branch/tag/ref name the worktree branched from (task capsule's
        /// `worktree_parent`). Required — there is no reliable default when
        /// opening a worktree directly (no "current branch of the main
        /// repo" concept from here).
        base_ref: String,
    }
    let params: P = serde_json::from_value(params).map_err(|e| format!("invalid params: {e}"))?;

    let repo = Repository::open(&params.path)
        .map_err(|e| format!("cannot open worktree at {}: {e}", params.path))?;

    let head = repo.head().map_err(|e| format!("cannot read HEAD: {e}"))?;
    let head_oid = head
        .target()
        .ok_or_else(|| "HEAD is not a direct reference (detached/unborn?)".to_string())?;
    let branch_name = head.shorthand().unwrap_or("HEAD").to_string();

    let base_obj = repo
        .revparse_single(&params.base_ref)
        .map_err(|e| format!("cannot resolve base_ref '{}': {e}", params.base_ref))?;
    let base_oid = base_obj.id();

    let (ahead, behind) = repo
        .graph_ahead_behind(head_oid, base_oid)
        .map_err(|e| format!("cannot compute ahead/behind: {e}"))?;

    let merge_base_oid = repo
        .merge_base(head_oid, base_oid)
        .map_err(|e| format!("cannot compute merge-base: {e}"))?;

    let merge_base_tree = repo
        .find_commit(merge_base_oid)
        .and_then(|c| c.tree())
        .map_err(|e| format!("cannot read merge-base tree: {e}"))?;
    let head_tree = repo
        .find_commit(head_oid)
        .and_then(|c| c.tree())
        .map_err(|e| format!("cannot read HEAD tree: {e}"))?;

    let diff = repo
        .diff_tree_to_tree(Some(&merge_base_tree), Some(&head_tree), None)
        .map_err(|e| format!("cannot diff trees: {e}"))?;

    let mut files = Vec::new();
    let mut total_add = 0usize;
    let mut total_del = 0usize;
    let delta_count = diff.deltas().len();
    for i in 0..delta_count {
        let Some(delta) = diff.get_delta(i) else {
            continue;
        };
        let path = delta
            .new_file()
            .path()
            .or_else(|| delta.old_file().path())
            .map(|p| p.to_string_lossy().into_owned())
            .unwrap_or_default();
        let kind = match delta.status() {
            git2::Delta::Added => "added",
            git2::Delta::Deleted => "deleted",
            git2::Delta::Modified => "modified",
            git2::Delta::Renamed => "renamed",
            git2::Delta::Copied => "copied",
            git2::Delta::Typechange => "typechange",
            _ => "other",
        }
        .to_string();
        let (add, del) = match git2::Patch::from_diff(&diff, i) {
            Ok(Some(patch)) => patch
                .line_stats()
                .map(|(_ctx, add, del)| (add, del))
                .unwrap_or((0, 0)),
            _ => (0, 0),
        };
        total_add += add;
        total_del += del;
        files.push(DiffFileStat {
            path,
            kind,
            add,
            del,
        });
    }

    // Dirty: uncommitted changes in the worktree (mirrors `status()`).
    let statuses = repo
        .statuses(Some(
            git2::StatusOptions::new()
                .include_untracked(true)
                .recurse_untracked_dirs(true),
        ))
        .map_err(|e| format!("cannot get status: {e}"))?;
    let dirty = !statuses.is_empty();

    let file_count = files.len();
    Ok(DiffSummaryResult {
        base: params.base_ref,
        branch: branch_name,
        ahead,
        behind,
        dirty,
        files,
        total_add,
        total_del,
        file_count,
    })
}

/// Remove a worktree only if it has no uncommitted changes.
/// Delegates to `remove()` with `force=false` (the default).
pub fn safe_remove(params: serde_json::Value) -> Result<(), String> {
    // remove() now checks dirty by default (force=false)
    remove(params)
}

/// Detect orphan worktrees left behind by crashed sessions.
/// Scans common project directories for `term-mesh_wt_*` directories.
/// Does NOT auto-delete — only logs warnings so the user or admin can investigate.
pub fn detect_orphan_worktrees() {
    let home = match dirs::home_dir() {
        Some(h) => h,
        None => return,
    };

    let search_dirs = [
        home.join("work"),
        home.join("projects"),
        home.join("dev"),
        home.join("src"),
        home.clone(),
    ];

    let mut orphans = Vec::new();

    for dir in &search_dirs {
        if !dir.is_dir() {
            continue;
        }
        if let Ok(entries) = std::fs::read_dir(dir) {
            for entry in entries.flatten() {
                let name = entry.file_name();
                let name_str = name.to_string_lossy();
                if name_str.starts_with("term-mesh_wt_") && entry.path().is_dir() {
                    orphans.push(entry.path());
                }
            }
        }
    }

    // Also scan the default worktree base directory
    let default_wt_base = home.join(".term-mesh").join("worktrees");
    if default_wt_base.is_dir() {
        if let Ok(entries) = std::fs::read_dir(&default_wt_base) {
            for entry in entries.flatten() {
                if entry.path().is_dir() {
                    // Each subdirectory is a repo-name folder, scan inside
                    if let Ok(inner) = std::fs::read_dir(entry.path()) {
                        for inner_entry in inner.flatten() {
                            let name = inner_entry.file_name();
                            let name_str = name.to_string_lossy();
                            if name_str.starts_with("term-mesh_wt_") && inner_entry.path().is_dir()
                            {
                                orphans.push(inner_entry.path());
                            }
                        }
                    }
                }
            }
        }
    }

    if orphans.is_empty() {
        tracing::debug!("no orphan worktrees detected");
    } else {
        tracing::warn!(
            "detected {} orphan worktree(s) — manual cleanup may be needed:",
            orphans.len()
        );
        for path in &orphans {
            tracing::warn!("  orphan: {}", path.display());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::Command;

    /// Returns `(tempdir, repo_path, base_dir)`.
    ///
    /// `base_dir` matters: `create()` falls back to `~/.term-mesh/worktrees`
    /// when the caller omits it, so a test that leaves it out writes worktrees
    /// into the developer's real home directory and never cleans them up.
    /// Every test here must pass the returned `base_dir`.
    fn init_temp_repo() -> (tempfile::TempDir, String, String) {
        let dir = tempfile::tempdir().unwrap();
        let repo_path = dir.path().join("repo");
        std::fs::create_dir(&repo_path).unwrap();
        let base_dir = dir.path().join("wt-base");
        std::fs::create_dir(&base_dir).unwrap();

        // Initialize git repo with an initial commit
        Command::new("git")
            .args(["init"])
            .current_dir(&repo_path)
            .output()
            .unwrap();
        Command::new("git")
            .args(["config", "user.email", "test@test.com"])
            .current_dir(&repo_path)
            .output()
            .unwrap();
        Command::new("git")
            .args(["config", "user.name", "Test"])
            .current_dir(&repo_path)
            .output()
            .unwrap();

        // Create an initial commit (required for HEAD)
        let file = repo_path.join("README.md");
        std::fs::write(&file, "# test").unwrap();
        Command::new("git")
            .args(["add", "."])
            .current_dir(&repo_path)
            .output()
            .unwrap();
        Command::new("git")
            .args(["commit", "-m", "init"])
            .current_dir(&repo_path)
            .output()
            .unwrap();

        let path_str = repo_path.to_string_lossy().into_owned();
        let base_str = base_dir.to_string_lossy().into_owned();
        (dir, path_str, base_str)
    }

    #[test]
    fn create_and_list_worktree() {
        let (_dir, repo_path, base_dir) = init_temp_repo();

        let params = serde_json::json!({
            "repo_path": repo_path,
            "base_dir": base_dir,
        });
        let info = create(params).unwrap();
        assert!(info.name.starts_with("term-mesh_wt_"));
        assert!(info.branch.starts_with("term-mesh/"));
        assert!(std::path::Path::new(&info.path).exists());

        // List should contain our worktree
        let list_params = serde_json::json!({ "repo_path": repo_path });
        let worktrees = list(list_params).unwrap();
        assert_eq!(worktrees.len(), 1);
        assert_eq!(worktrees[0].name, info.name);
    }

    #[test]
    fn create_and_remove_worktree() {
        let (_dir, repo_path, base_dir) = init_temp_repo();

        let params = serde_json::json!({
            "repo_path": repo_path,
            "base_dir": base_dir,
        });
        let info = create(params).unwrap();

        let remove_params = serde_json::json!({
            "repo_path": repo_path,
            "name": info.name,
        });
        remove(remove_params).unwrap();

        // Should be gone from list
        let list_params = serde_json::json!({ "repo_path": repo_path });
        let worktrees = list(list_params).unwrap();
        assert!(worktrees.is_empty());
    }

    #[test]
    fn create_with_custom_branch() {
        let (_dir, repo_path, base_dir) = init_temp_repo();

        let params = serde_json::json!({
            "repo_path": repo_path,
            "base_dir": base_dir,
            "branch": "custom-branch",
        });
        let info = create(params).unwrap();
        assert_eq!(info.branch, "custom-branch");
    }

    #[test]
    fn create_reports_the_commit_it_branched_from() {
        let (_dir, repo_path, base_dir) = init_temp_repo();
        let head = Repository::open(&repo_path)
            .unwrap()
            .head()
            .unwrap()
            .peel_to_commit()
            .unwrap()
            .id()
            .to_string();

        let info = create(serde_json::json!({
            "repo_path": repo_path,
            "base_dir": base_dir,
        }))
        .unwrap();
        assert_eq!(info.start_commit.as_deref(), Some(head.as_str()));
        let wire = serde_json::to_value(&info).unwrap();
        assert_eq!(wire["start_commit"], serde_json::json!(head));

        let listed = list(serde_json::json!({ "repo_path": repo_path })).unwrap();
        assert_eq!(listed[0].start_commit, None);
        let listed_wire = serde_json::to_value(&listed[0]).unwrap();
        assert!(listed_wire.get("start_commit").is_none());
    }

    #[test]
    fn create_renames_unowned_ancestor_leaf_branch() {
        let (_dir, repo_path, base_dir) = init_temp_repo();
        let repo = Repository::open(&repo_path).unwrap();
        let commit = repo.head().unwrap().peel_to_commit().unwrap();
        repo.branch("team/x/executor", &commit, false).unwrap();
        let legacy_target = repo
            .find_branch("team/x/executor", git2::BranchType::Local)
            .unwrap()
            .get()
            .target()
            .unwrap();

        let created = create(serde_json::json!({
            "repo_path": repo_path,
            "base_dir": base_dir,
            "branch": "team/x/executor/inst-1",
        }))
        .unwrap();

        assert_eq!(created.branch, "team/x/executor/inst-1");
        assert!(repo
            .find_branch("team/x/executor", git2::BranchType::Local)
            .is_err());
        let legacy = repo
            .branches(Some(git2::BranchType::Local))
            .unwrap()
            .filter_map(|branch| {
                branch
                    .ok()
                    .and_then(|(branch, _)| branch.name().ok().flatten().map(str::to_owned))
            })
            .find(|name| name.starts_with("team/x/executor-legacy-"))
            .unwrap();
        assert_eq!(
            repo.find_branch(&legacy, git2::BranchType::Local)
                .unwrap()
                .get()
                .target(),
            Some(legacy_target)
        );
    }

    #[test]
    fn rollback_keeps_a_worktree_this_call_did_not_create() {
        let (dir, repo_path, _base_dir) = init_temp_repo();
        let repo = Repository::open(&repo_path).unwrap();
        let commit = repo.head().unwrap().peel_to_commit().unwrap();
        repo.branch("keep-branch", &commit, false).unwrap();
        let keep_path = dir.path().join("keep-wt");
        let keep_ref = repo
            .find_branch("keep-branch", git2::BranchType::Local)
            .unwrap()
            .into_reference();
        repo.worktree(
            "keep",
            &keep_path,
            Some(git2::WorktreeAddOptions::new().reference(Some(&keep_ref))),
        )
        .unwrap();
        std::fs::write(keep_path.join("user-work.txt"), "unsaved").unwrap();
        repo.branch("team/x/executor-legacy-abc", &commit, false)
            .unwrap();

        let error = rollback_legacy_renames(
            &repo,
            "team/x/executor/inst-1",
            "keep",
            false,
            false,
            &[(
                "team/x/executor".to_string(),
                "team/x/executor-legacy-abc".to_string(),
            )],
            "cannot create worktree: name in use".to_string(),
        );

        assert!(!error.contains("rollback failed"), "{error}");
        assert!(repo.find_worktree("keep").is_ok());
        assert!(keep_path.join("user-work.txt").exists());
        assert!(repo
            .find_branch("team/x/executor", git2::BranchType::Local)
            .is_ok());
    }

    #[test]
    fn create_restores_renamed_legacy_branch_when_worktree_creation_fails() {
        let (dir, repo_path, base_dir) = init_temp_repo();
        let repo = Repository::open(&repo_path).unwrap();
        let commit = repo.head().unwrap().peel_to_commit().unwrap();
        repo.branch("team/x/executor", &commit, false).unwrap();
        // A file where the per-repo directory belongs fails create_dir_all
        // after the legacy rename and the new branch creation.
        std::fs::write(std::path::Path::new(&base_dir).join("repo"), "blocker").unwrap();

        let error = create(serde_json::json!({
            "repo_path": repo_path,
            "base_dir": base_dir,
            "branch": "team/x/executor/inst-1",
        }))
        .unwrap_err();

        assert!(error.contains("cannot create worktree base dir"), "{error}");
        assert!(!error.contains("rollback failed"), "{error}");
        assert_eq!(
            repo.find_branch("team/x/executor", git2::BranchType::Local)
                .unwrap()
                .get()
                .target(),
            Some(commit.id())
        );
        let names: Vec<String> = repo
            .branches(Some(git2::BranchType::Local))
            .unwrap()
            .filter_map(|b| {
                b.ok()
                    .and_then(|(b, _)| b.name().ok().flatten().map(str::to_owned))
            })
            .collect();
        assert!(
            !names
                .iter()
                .any(|n| n.contains("-legacy-") || n == "team/x/executor/inst-1"),
            "{names:?}"
        );
        drop(dir);
    }

    #[test]
    fn create_rejects_ancestor_leaf_checked_out_by_live_worktree() {
        let (_dir, repo_path, base_dir) = init_temp_repo();
        let live = create(serde_json::json!({
            "repo_path": repo_path,
            "base_dir": base_dir,
            "branch": "team/x/executor",
        }))
        .unwrap();

        let error = create(serde_json::json!({
            "repo_path": repo_path,
            "base_dir": base_dir,
            "branch": "team/x/executor/inst-1",
        }))
        .unwrap_err();

        assert!(error.contains("branch path conflict"), "{error}");
        assert!(error.contains(&live.path), "{error}");
        assert!(Repository::open(&repo_path)
            .unwrap()
            .find_branch("team/x/executor", git2::BranchType::Local)
            .is_ok());
    }

    #[test]
    fn create_rejects_ancestor_leaf_checked_out_by_main_repository() {
        let (_dir, repo_path, base_dir) = init_temp_repo();
        let repo_path_buf = std::path::PathBuf::from(&repo_path);
        let repo = Repository::open(&repo_path).unwrap();
        let commit = repo.head().unwrap().peel_to_commit().unwrap();
        repo.branch("team/x/executor", &commit, false).unwrap();
        Command::new("git")
            .args(["checkout", "team/x/executor"])
            .current_dir(&repo_path_buf)
            .output()
            .unwrap();

        let error = create(serde_json::json!({
            "repo_path": repo_path,
            "base_dir": base_dir,
            "branch": "team/x/executor/inst-1",
        }))
        .unwrap_err();

        assert!(error.contains("branch path conflict"), "{error}");
        assert!(Repository::open(&repo_path_buf)
            .unwrap()
            .find_branch("team/x/executor", git2::BranchType::Local)
            .is_ok());
    }

    #[test]
    fn create_rejects_ancestor_leaf_owned_by_invalid_worktree() {
        let (_dir, repo_path, base_dir) = init_temp_repo();
        let live = create(serde_json::json!({
            "repo_path": repo_path,
            "base_dir": base_dir,
            "branch": "team/x/executor",
        }))
        .unwrap();
        std::fs::remove_dir_all(&live.path).unwrap();

        let error = create(serde_json::json!({
            "repo_path": repo_path,
            "base_dir": base_dir,
            "branch": "team/x/executor/inst-1",
        }))
        .unwrap_err();

        assert!(error.contains("branch path conflict"), "{error}");
        assert!(error.contains(&live.path), "{error}");
        assert!(Repository::open(&repo_path)
            .unwrap()
            .find_branch("team/x/executor", git2::BranchType::Local)
            .is_ok());
    }

    #[test]
    fn create_rejects_ancestor_leaf_owned_by_rebase_metadata() {
        let (_dir, repo_path, base_dir) = init_temp_repo();
        let live = create(serde_json::json!({
            "repo_path": repo_path,
            "base_dir": base_dir,
            "branch": "team/x/executor",
        }))
        .unwrap();
        Command::new("git")
            .args(["checkout", "--detach"])
            .current_dir(&live.path)
            .output()
            .unwrap();
        let repo = Repository::open(&repo_path).unwrap();
        std::fs::create_dir_all(
            repo.path()
                .join("worktrees")
                .join(&live.name)
                .join("rebase-merge"),
        )
        .unwrap();
        std::fs::write(
            repo.path()
                .join("worktrees")
                .join(&live.name)
                .join("rebase-merge/head-name"),
            "refs/heads/team/x/executor\n",
        )
        .unwrap();

        let error = create(serde_json::json!({
            "repo_path": repo_path,
            "base_dir": base_dir,
            "branch": "team/x/executor/inst-1",
        }))
        .unwrap_err();

        assert!(error.contains("branch path conflict"), "{error}");
        assert!(error.contains(&live.path), "{error}");
        assert!(repo
            .find_branch("team/x/executor", git2::BranchType::Local)
            .is_ok());
    }

    #[test]
    fn create_rejects_descendant_instance_branch() {
        let (_dir, repo_path, base_dir) = init_temp_repo();
        let repo = Repository::open(&repo_path).unwrap();
        let commit = repo.head().unwrap().peel_to_commit().unwrap();
        repo.branch("team/y/executor/inst-1", &commit, false)
            .unwrap();

        let error = create(serde_json::json!({
            "repo_path": repo_path,
            "base_dir": base_dir,
            "branch": "team/y",
        }))
        .unwrap_err();

        assert!(
            error.contains("existing per-agent instance branch"),
            "{error}"
        );
        assert!(error.contains("team/y/executor/inst-1"), "{error}");
    }

    #[test]
    fn invalid_repo_path_returns_error() {
        let params = serde_json::json!({
            "repo_path": "/nonexistent/path/to/repo",
        });
        let result = create(params);
        assert!(result.is_err());
        assert!(result.unwrap_err().contains("cannot open repo"));
    }

    #[test]
    fn create_same_branch_preserves_live_worktree_and_returns_conflict() {
        let (_dir, repo_path, base_dir) = init_temp_repo();

        // First creation with a named branch
        let params = serde_json::json!({
            "repo_path": repo_path,
            "base_dir": base_dir,
            "branch": "team/test-team",
        });
        let info1 = create(params).unwrap();
        assert_eq!(info1.branch, "team/test-team");
        assert!(std::path::Path::new(&info1.path).exists());

        let live_readme = std::path::Path::new(&info1.path).join("README.md");
        let wt_repo = Repository::open(&info1.path).unwrap();
        assert!(wt_repo.statuses(None).unwrap().is_empty());

        // A second create must not delete a valid linked worktree.
        let params2 = serde_json::json!({
            "repo_path": repo_path,
            "base_dir": base_dir,
            "branch": "team/test-team",
        });
        let error = create(params2).unwrap_err();
        assert!(error.contains("worktree conflict"), "{error}");
        assert!(error.contains(&info1.name), "{error}");
        assert!(error.contains(&info1.path), "{error}");
        assert_eq!(std::fs::read_to_string(live_readme).unwrap(), "# test");
        assert!(std::path::Path::new(&info1.path).exists());
    }

    #[test]
    fn create_same_branch_prunes_only_missing_worktree_metadata() {
        let (_dir, repo_path, base_dir) = init_temp_repo();
        let params = serde_json::json!({
            "repo_path": repo_path,
            "base_dir": base_dir,
            "branch": "team/stale-team",
        });
        let first = create(params).unwrap();
        std::fs::remove_dir_all(&first.path).unwrap();

        let replacement = create(serde_json::json!({
            "repo_path": repo_path,
            "base_dir": base_dir,
            "branch": "team/stale-team",
        }))
        .unwrap();

        assert_eq!(replacement.branch, "team/stale-team");
        assert_ne!(replacement.name, first.name);
        assert!(std::path::Path::new(&replacement.path).exists());
    }

    #[test]
    fn create_same_branch_keeps_branch_owned_by_second_missing_worktree() {
        let (_dir, repo_path, base_dir) = init_temp_repo();
        let first = create(serde_json::json!({
            "repo_path": repo_path,
            "base_dir": base_dir,
            "branch": "team/double-stale",
        }))
        .unwrap();
        let second = create(serde_json::json!({
            "repo_path": repo_path,
            "base_dir": base_dir,
            "branch": "team/other",
        }))
        .unwrap();
        std::fs::remove_dir_all(&first.path).unwrap();
        std::fs::remove_dir_all(&second.path).unwrap();
        let repo = Repository::open(&repo_path).unwrap();
        std::fs::write(
            repo.path()
                .join("worktrees")
                .join(&second.name)
                .join("HEAD"),
            "ref: refs/heads/team/double-stale\n",
        )
        .unwrap();

        let error = create(serde_json::json!({
            "repo_path": repo_path,
            "base_dir": base_dir,
            "branch": "team/double-stale",
        }))
        .unwrap_err();

        assert!(error.contains("still checked out"), "{error}");
        assert!(repo
            .find_branch("team/double-stale", git2::BranchType::Local)
            .is_ok());
    }

    #[test]
    fn default_prune_preserves_worktree_restored_after_validation() {
        let (_dir, repo_path, base_dir) = init_temp_repo();
        let created = create(serde_json::json!({
            "repo_path": repo_path,
            "base_dir": base_dir,
            "branch": "team/restored",
        }))
        .unwrap();
        let live_path = std::path::PathBuf::from(&created.path);
        let hidden_path = live_path.with_extension("hidden");
        std::fs::rename(&live_path, &hidden_path).unwrap();

        let repo = Repository::open(&repo_path).unwrap();
        let worktree = repo.find_worktree(&created.name).unwrap();
        assert!(worktree.validate().is_err());

        // This is the validate/prune race: another process restores the
        // checkout after the caller observed invalid metadata.
        std::fs::rename(&hidden_path, &live_path).unwrap();
        let mut prune_options = git2::WorktreePruneOptions::new();
        assert!(worktree.prune(Some(&mut prune_options)).is_err());
        assert!(repo.find_worktree(&created.name).is_ok());
        assert!(live_path.exists());
        assert!(repo
            .find_branch("team/restored", git2::BranchType::Local)
            .is_ok());
    }

    #[test]
    fn rollback_remove_deletes_clean_created_branch_for_retry() {
        let (_dir, repo_path, base_dir) = init_temp_repo();
        let branch = "team/retry/executor/instance-1";
        let first = create(serde_json::json!({
            "repo_path": repo_path,
            "base_dir": base_dir,
            "branch": branch,
        }))
        .unwrap();

        remove(serde_json::json!({
            "repo_path": repo_path,
            "name": first.name,
            "delete_branch": true,
        }))
        .unwrap();

        let repo = Repository::open(&repo_path).unwrap();
        assert!(repo.find_branch(branch, git2::BranchType::Local).is_err());
        assert!(!std::path::Path::new(&first.path).exists());
        let retry = create(serde_json::json!({
            "repo_path": repo_path,
            "base_dir": base_dir,
            "branch": branch,
        }))
        .unwrap();
        assert_eq!(retry.branch, branch);
    }

    #[test]
    fn create_with_base_dir() {
        let (_dir, repo_path, _base_dir) = init_temp_repo();
        let base = tempfile::tempdir().unwrap();
        let params = serde_json::json!({
            "repo_path": repo_path,
            "base_dir": base.path().to_string_lossy(),
        });
        let info = create(params).unwrap();
        assert!(info
            .path
            .starts_with(&base.path().to_string_lossy().to_string()));
        assert!(std::path::Path::new(&info.path).exists());
    }

    // ────────────────────────────────────────────────────────────────────
    // Mission Control approval queue: diff_summary
    // ────────────────────────────────────────────────────────────────────

    fn commit_all(repo_path: &std::path::Path, message: &str) {
        Command::new("git")
            .args(["add", "."])
            .current_dir(repo_path)
            .output()
            .unwrap();
        Command::new("git")
            .args(["commit", "-m", message])
            .current_dir(repo_path)
            .output()
            .unwrap();
    }

    #[test]
    fn diff_summary_reports_file_stats_relative_to_base() {
        let (_dir, repo_path, base_dir) = init_temp_repo();
        let repo_path_buf = std::path::PathBuf::from(&repo_path);

        // Create the worktree off `main`/`master` (whatever init_temp_repo
        // named it) — this is `base_ref`.
        let base_branch = {
            let out = Command::new("git")
                .args(["branch", "--show-current"])
                .current_dir(&repo_path_buf)
                .output()
                .unwrap();
            String::from_utf8_lossy(&out.stdout).trim().to_string()
        };

        let info = create(serde_json::json!({
            "repo_path": repo_path,
            "base_dir": base_dir,
        }))
        .unwrap();
        let wt_path = std::path::PathBuf::from(&info.path);

        // One added file, one modified file, on the worktree branch.
        std::fs::write(wt_path.join("README.md"), "# test\nmore content\n").unwrap();
        std::fs::write(wt_path.join("NEW.md"), "brand new file\n").unwrap();
        commit_all(&wt_path, "agent change");

        let result = diff_summary(serde_json::json!({
            "path": info.path,
            "base_ref": base_branch,
        }))
        .expect("diff_summary should succeed");

        assert_eq!(result.branch, info.branch);
        assert_eq!(result.base, base_branch);
        assert_eq!(result.ahead, 1);
        assert_eq!(result.behind, 0);
        assert!(!result.dirty, "worktree has no uncommitted changes");
        assert_eq!(result.file_count, 2);
        assert!(result.total_add > 0);

        let new_file = result
            .files
            .iter()
            .find(|f| f.path == "NEW.md")
            .expect("NEW.md present");
        assert_eq!(new_file.kind, "added");
        let modified = result
            .files
            .iter()
            .find(|f| f.path == "README.md")
            .expect("README.md present");
        assert_eq!(modified.kind, "modified");
    }

    #[test]
    fn diff_summary_flags_dirty_worktree() {
        let (_dir, repo_path, base_dir) = init_temp_repo();
        let base_branch = {
            let out = Command::new("git")
                .args(["branch", "--show-current"])
                .current_dir(std::path::Path::new(&repo_path))
                .output()
                .unwrap();
            String::from_utf8_lossy(&out.stdout).trim().to_string()
        };
        let info = create(serde_json::json!({
            "repo_path": repo_path,
            "base_dir": base_dir,
        }))
        .unwrap();
        let wt_path = std::path::PathBuf::from(&info.path);

        // Uncommitted change only — no commit.
        std::fs::write(wt_path.join("README.md"), "# test\nuncommitted\n").unwrap();

        let result = diff_summary(serde_json::json!({
            "path": info.path,
            "base_ref": base_branch,
        }))
        .expect("diff_summary should succeed");
        assert!(result.dirty);
        assert_eq!(result.ahead, 0, "no commits made, only a dirty file");
        assert_eq!(
            result.file_count, 0,
            "diff is tree-to-tree, not working dir"
        );
    }

    #[test]
    fn diff_summary_rejects_unknown_base_ref() {
        let (_dir, repo_path, base_dir) = init_temp_repo();
        let info = create(serde_json::json!({
            "repo_path": repo_path,
            "base_dir": base_dir,
        }))
        .unwrap();
        let err = diff_summary(serde_json::json!({
            "path": info.path,
            "base_ref": "does-not-exist",
        }))
        .unwrap_err();
        assert!(err.contains("cannot resolve base_ref"), "got: {err}");
    }

    #[test]
    fn diff_summary_rejects_nonexistent_path() {
        let err = diff_summary(serde_json::json!({
            "path": "/nonexistent/worktree/path",
            "base_ref": "main",
        }))
        .unwrap_err();
        assert!(err.contains("cannot open worktree"), "got: {err}");
    }
}
