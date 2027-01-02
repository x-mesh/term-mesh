// term-mesh mobile remote control (docs/mobile-remote-control.md §4.5).
//
// Talks only to the same-origin API served by http_mobile.rs:
//   GET  /api/targets
//   GET  /api/targets/{id}/screen?lines=N
//   GET  /api/targets/{id}/requests        (leader targets)
//   POST /api/targets/{id}/text {text, request_id, mode?, submit?}
//   POST /api/targets/{id}/key  {key}
//   GET  /api/targets/{id}/models         (terminal panes running Claude/Codex)
//   POST /api/targets/{id}/model {model, save_default?, custom?}
//   GET  /api/targets/{id}/prompt         (approval question + live preview)
//   POST /api/targets/{id}/prompt {fingerprint, index}
//   GET  /api/targets/{id}/effort         (Claude terminal panes)
//   POST /api/targets/{id}/effort {level, save_default?}
// The host is the source of truth. Only the per-target Chat/Terminal view
// preference is kept locally; screen and transcript data are always fetched.

(function () {
  'use strict';

  var POLL_MS = 2000;
  var DONE_MARK = '✓ ';
  var DONE_BUZZ_MS = 180;
  var COPIED_MS = 1500;
  var PROMPT_CONTEXT_SHOWN = 2;
  var SCREEN_LINES = 200;
  var BOTTOM_SLACK_PX = 24;
  var KEYBOARD_ROW_PX = 80;
  var KEYBOARD_OPEN_RATIO = 0.55;
  var KEYBOARD_OPEN_MS = 800;
  var PAN_SETTLE_MS = 150;
  // xterm-style 16-color palette; 16–231 is the 6x6x6 cube, 232–255 grays.
  var ANSI16 = [
    '#000000', '#cd3131', '#0dbc79', '#e5e510', '#2472c8', '#bc3fbc', '#11a8cd', '#e5e5e5',
    '#666666', '#f14c4c', '#23d18b', '#f5f543', '#3b8eea', '#d670d6', '#29b8db', '#ffffff'
  ];

  // English is the source text. A browser whose language is Korean reads this
  // table; a string missing from it shows in English.
  var KO = {
    'The connection is slow. Reconnecting.': '연결이 지연됩니다. 다시 연결을 시도합니다.',
    "Couldn't confirm the send. Send the same message again to retry.": '전송 결과를 확인하지 못했습니다. 같은 메시지를 다시 보내 재시도하세요.',
    'Not signed in: connect through Tailscale Serve': '인증 없음: Tailscale Serve를 통해 접속하세요',
    'This tailnet account is not on the allow list': '이 tailnet 계정은 허용 목록에 없습니다',
    'This pane is no longer exposed (/rc on)': '이 pane은 더 이상 노출되지 않습니다 (/rc on)',
    'The pane is gone': 'pane이 사라졌습니다',
    "Can't reach the term-mesh app": 'term-mesh 앱에 연결할 수 없습니다',
    'This pane was exposed with keys=none': '이 pane은 keys=none 으로 노출되었습니다',
    'Key not allowed': '허용되지 않은 키',
    'The page was updated. Reload, then send again': '페이지가 업데이트되었습니다. 새로고침한 뒤 다시 보내세요',
    'Unknown view mode. Reload, then send again': '잘못된 보기 모드입니다. 새로고침한 뒤 다시 보내세요',
    'another Mac': '다른 Mac',
    'Mobile gateway: {gateway} · actual terminal: {host} (relay)': '모바일 gateway: {gateway} · 실제 terminal: {host} (relay)',
    'Message to {name}…': '{name}에게 보낼 턴…',
    'Message…': '메시지…',
    'Copy': '복사',
    'Copied': '복사됨',
    'Copy failed': '복사 실패',
    'No conversation yet': '아직 대화가 없어요',
    'Thinking…': '생각 중…',
    'Working…': '작업 중…',
    'Idle': '대기 중',
    'Stopped': '중지됨',
    'New session. Send the first message and the conversation appears here.': '새 세션이에요. 첫 메시지를 보내면 여기에 대화가 쌓여요.',
    'New session · waiting for the first message': '새 세션 · 첫 메시지를 기다리는 중',
    'Other answer': 'Other 답변',
    'Choose an answer for each question.': '각 질문을 선택하세요.',
    'The question has expired.': '질문이 만료되었습니다.',
    'Sending…': '보내는 중…',
    'just now': '방금',
    '{n} min ago': '{n}분 전',
    '{n} h ago': '{n}시간 전',
    '{n} d ago': '{n}일 전',
    'woken {n}×': '알림 {n}회',
    'Loading the list…': '목록을 불러오는 중…',
    "Couldn't load the list. {error}": '목록을 불러오지 못했습니다. {error}',
    'No results.': '검색 결과가 없습니다.',
    'No commands or skills to show.': '표시할 명령이나 스킬이 없습니다.',
    'Retry': '다시 시도',
    'Skill': '스킬',
    'Command': '명령',
    'Built-in': '기본',
    'Project': '프로젝트',
    'User': '사용자',
    'Plugin': '플러그인',
    'Choose a model': '모델 선택',
    'Reasoning effort': '추론 강도',
    'Reading the terminal menu…': '터미널 메뉴를 읽는 중…',
    'Current: {model}': '현재: {model}',
    'Current': '현재',
    'Changing…': '바꾸는 중…',
    'Changing it from the terminal menu…': '터미널 메뉴에서 바꾸는 중…',
    '{command} {id} sent': '{command} {id} 보냄',
    'this session only': '이 세션만',
    'saved as default': '기본값으로 저장됨',
    "Couldn't change it. {error}": '바꾸지 못했습니다. {error}',
    "{app} · {host} · Only this app's panes appear here.": '{app} · {host} · 이 앱의 pane만 보입니다.',
    'No panes are exposed.': '노출된 pane이 없습니다.',
    'To list every pane here, turn on Show All Panes in Settings > Mobile Remote Control on the Mac.': '모든 pane을 여기에 표시하려면 Mac의 설정 > 모바일 원격 제어에서 모든 패널 표시를 켜세요.',
    'To show one pane, run one of these in it.': 'pane 하나만 표시하려면 그 안에서 다음 중 하나를 실행하세요.',
    'Panes': 'pane 목록',
    'All panes': '전체 pane',
    'All panes, {n} waiting': '전체 pane, 확인할 pane {n}개',
    'Search panes': 'pane 검색',
    'No pane matches.': '일치하는 pane이 없습니다.',
    'Sort panes': 'pane 정렬',
    'By workspace': '워크스페이스별',
    'By activity': '활동순',
    'By project': '프로젝트순',
    'By name': '이름순',
    'Last answered': '최근 답변순',
    'Shells': '셸',
    'All {n}': '전체 {n}',
    'Agents {n}': '에이전트 {n}',
    'Shells {n}': '셸 {n}',
    'Needs attention': '확인 필요',
    'Recent': '최근',
    'Working': '작업 중',
    'Waiting for input': '입력 대기',
    'Other panes': '기타 pane',
    'shell': '셸',
    'read only': '읽기 전용',
    'Claude·Codex input box:': 'Claude·Codex 입력창:',
    'Shell:': '셸:',
    '↓ Latest': '↓ 최신',
    'Terminal preview': '터미널 미리보기',
    '↓ New messages': '↓ 새 메시지',
    'Stop': '중단',
    'Approval request': '승인 요청',
    'Question': '질문',
    'Submit': '확인',
    'Choose a command or skill': '명령·스킬 선택',
    'Commands & skills': '명령·스킬',
    'Close': '닫기',
    'Search by name or description': '이름이나 설명으로 검색',
    'Search commands and skills': '명령·스킬 검색',
    'List filter': '목록 필터',
    'All': '전체',
    'Commands': '명령',
    'Skills': '스킬',
    'Commands and skills': '명령·스킬 목록',
    'Selecting one adds it to the message box.': '선택하면 입력창에 추가됩니다.',
    'Models': '모델 목록',
    'Enter a model id': '모델 id 직접 입력',
    'Model id': '모델 id',
    'Apply': '적용',
    'Quick keys': '빠른 키',
    'Message': '메시지',
    'Send': '보내기',
    'Recipient host: {host}': '수신 호스트: {host}',
    'chat': '채팅',
    'chat transcript · read only': '채팅 기록 · 읽기 전용',
    'chat transcript · read only (keys=none)': '채팅 기록 · 읽기 전용 (keys=none)',
    'terminal · read only (keys=none)': '터미널 · 읽기 전용 (keys=none)',
    'leader': '리더',
    'no exposed panes': '노출된 pane 없음',
    'Activity': '활동',
    'Running': '실행 중',
    'Running · {n} failed': '실행 중 · {n}개 실패',
    '{n} failed': '{n}개 실패',
    'Failed': '실패',
    'Done': '완료',
    'Input': '입력',
    'Output': '출력',
    'Leader': '리더',
    'You': '나',
    'In progress': '진행 중',
    'Completed': '완료됨',
    'sending…': '보내는 중…',
    'key {key}…': '{key} 키 보내는 중…',
    'sent {key}': '{key} 보냄',
    'interrupted': '중단됨',
    '{n} command': '명령 {n}개',
    '{n} commands': '명령 {n}개',
    '{tool} failed: {error}': '{tool} 실패: {error}',
    '{tool} failed': '{tool} 실패',
    'Edit': '편집',
    'Tool': '도구',
    'Ran {n} commands': '명령 {n}개 실행',
    'Ran command': '명령 실행',
    'Agent': '에이전트',
    'failed': '실패',
    'done': '완료',
    'Chat': '채팅',
    'Term': '터미널',
    'connecting…': '연결 중…',
    'durable requests': '보관된 요청',
    'view mode': '보기 모드',
    'refresh': '새로 고침',
    // Text the daemon sends in English (errors, warnings, built-in command help).
    'Summarize the conversation to free context': '대화 요약으로 컨텍스트 정리',
    'Review code changes': '코드 변경 검토',
    'List skills': '스킬 목록 보기',
    'Set run permissions': '실행 권한 설정',
    'Show MCP connections': 'MCP 연결 보기',
    'Create project instructions': '프로젝트 지침 생성',
    'Use plan mode': '계획 모드 사용',
    'Resume an earlier conversation': '이전 대화 이어가기',
    'Show available commands': '사용할 수 있는 명령 보기',
    'Show token usage and cost': '토큰 사용량과 비용 보기',
    'Clear the conversation': '대화 초기화',
    'Show context usage': '컨텍스트 사용량 보기',
    'Choose reasoning effort': '추론 강도 선택',
    'Manage plugins': '플러그인 관리',
    'Show current status': '현재 상태 보기',
    'Show settings': '설정 보기',
    'Rewind to an earlier point': '이전 대화 지점으로 돌아가기',
    'Show session status and usage': '세션 상태와 사용량 보기',
    'Start a new conversation': '새 대화 시작',
    'Show file changes': '파일 변경 보기',
    'Fork the current conversation': '현재 대화 분기',
    'Add a file to the context': '파일을 컨텍스트에 추가',
    'Show app connections': '앱 연결 보기',
    'Use this command in the terminal CLI.': '터미널 CLI에서 사용하는 명령입니다.',
    'Some commands and skills could not be read. Reopen the list to retry.': '일부 명령·스킬을 읽지 못했습니다. 목록을 다시 열어 재시도하세요.',
    'Commands and skills of a remote agent cannot be listed yet.': '원격 에이전트의 명령·스킬 목록은 아직 조회할 수 없습니다.',
    'The plugin list could not be read. Reopen the list to retry.': '플러그인 목록을 읽지 못했습니다. 목록을 다시 열어 재시도하세요.',
    'The plugin list could not be loaded. Reopen the list to retry.': '플러그인 목록을 조회하지 못했습니다. 목록을 다시 열어 재시도하세요.',
    'The model is being changed. Try again in a moment.': '모델을 바꾸는 중입니다. 잠시 후 다시 시도하세요.',
    'Supported only in terminal panes.': '터미널 pane에서만 지원합니다.',
    'The question is no longer waiting for an answer.': '질문이 더 이상 대기 중이 아닙니다.',
    'The question changed.': '질문이 바뀌었습니다.',
    'The answer is incomplete.': '답변이 불완전합니다.',
    'The answer is not in a valid format.': '답변 형식이 유효하지 않습니다.',
    'The question state could not be saved.': '질문 상태를 저장할 수 없습니다.',
    'Some plugin commands and skills could not be read.': '일부 플러그인의 명령·스킬을 읽지 못했습니다.',
    'Some skills could not be read. Reopen the list to retry.': '일부 스킬을 읽지 못했습니다. 목록을 다시 열어 재시도하세요.',
    'The Codex skill list is unavailable.': 'Codex의 스킬 목록을 조회할 수 없습니다.',
    'Codex could not list its skills.': 'Codex의 스킬 목록을 조회하지 못했습니다.',
    'this CLI has no command catalog': '이 CLI에는 명령 목록이 없습니다.',
    'this pane has no supported CLI session': '이 pane에는 지원하는 CLI 세션이 없습니다.',
    'agent command environment is unavailable': '에이전트 명령 환경을 사용할 수 없습니다.',
    'command catalog failed': '명령 목록을 읽지 못했습니다.',
    'plugin catalog failed': '플러그인 목록을 읽지 못했습니다.',
    'Codex returned no skill catalog': 'Codex가 스킬 목록을 보내지 않았습니다.',
    'Codex input unavailable': 'Codex에 입력을 보낼 수 없습니다.',
    'Codex output unavailable': 'Codex의 출력을 읽을 수 없습니다.',
    'Codex catalog request failed': 'Codex에 목록을 요청하지 못했습니다.',
    'Codex catalog read failed': 'Codex의 목록 응답을 읽지 못했습니다.',
    'Codex catalog response is invalid': 'Codex의 목록 응답 형식이 올바르지 않습니다.',
    'Codex catalog response is empty': 'Codex의 목록 응답이 비어 있습니다.',
    'Codex catalog response is incomplete': 'Codex의 목록 응답이 중간에 끊겼습니다.',
    'Listing skills timed out. Try again.': '스킬 목록 조회 시간이 초과되었습니다. 다시 시도하세요.',
    'The model can be changed after the response finishes.': '응답이 끝난 뒤에 모델을 바꿀 수 있습니다.',
    'The terminal input box has a draft, so the model was not changed.': '터미널 입력창에 작성 중인 글이 있어 모델을 바꾸지 않았습니다.',
    'Another menu is open in the terminal.': '터미널에 다른 메뉴가 열려 있습니다.',
    'That question is already closed. Refresh the screen to check.': '그 질문은 이미 닫혔습니다. 화면을 새로 고쳐 확인하세요.',
    'The menu could not be closed. Press Esc in the terminal.': '메뉴를 닫지 못했습니다. 터미널에서 Esc를 누르세요.',
    'Listing models timed out.': '모델 목록 조회 시간이 초과됐습니다.',
    'Not in the model list: {name}': '목록에 없는 모델입니다: {name}',
    'Stopped because the terminal screen was not recognized: {line}': '터미널 화면을 알아보지 못해 중단했습니다: {line}'
  };
  var navigatorLanguage = window.navigator && window.navigator.language;
  var KOREAN = /^ko(-|$)/i.test(String(navigatorLanguage || ''));

  function tr(text, values) {
    var out = (KOREAN && KO[text]) || text;
    if (!values) { return out; }
    return out.replace(/\{(\w+)\}/g, function (match, name) {
      return Object.prototype.hasOwnProperty.call(values, name) ? String(values[name]) : match;
    });
  }

  // Server text with a value after the colon: the value is translated too,
  // because a screen-recognition failure wraps another server message.
  var KO_PATTERNS = [
    'Not in the model list: {name}',
    'Stopped because the terminal screen was not recognized: {line}'
  ];

  function trServer(text) {
    if (!KOREAN || typeof text !== 'string') { return text; }
    if (KO[text]) { return KO[text]; }
    for (var i = 0; i < KO_PATTERNS.length; i++) {
      var pattern = KO_PATTERNS[i];
      var open = pattern.indexOf('{');
      var prefix = pattern.slice(0, open);
      if (text.indexOf(prefix) === 0) {
        var values = {};
        values[pattern.slice(open + 1, pattern.indexOf('}'))] = trServer(text.slice(prefix.length));
        return tr(pattern, values);
      }
    }
    return text;
  }

  // index.html is written in English: marked text and these attributes are
  // looked up once at load.
  function localizePage() {
    if (!KOREAN || !document.querySelectorAll) { return; }
    if (document.documentElement) { document.documentElement.lang = 'ko'; }
    Array.prototype.forEach.call(document.querySelectorAll('[data-i18n]'), function (node) {
      node.textContent = tr(node.textContent);
    });
    ['placeholder', 'aria-label', 'title'].forEach(function (name) {
      Array.prototype.forEach.call(document.querySelectorAll('[' + name + ']'), function (node) {
        node.setAttribute(name, tr(node.getAttribute(name)));
      });
    });
  }

  var $ = function (id) { return document.getElementById(id); };
  var el = {
    back: $('back'),
    backCount: $('back-count'),
    brand: $('brand'),
    sessionTitle: $('session-title'),
    sessionName: $('session-name'),
    sessionPlace: $('session-place'),
    picker: $('picker'),
    pickerSearch: $('picker-search'),
    pickerSort: $('picker-sort'),
    pickerAll: $('picker-all'),
    pickerAgents: $('picker-agents'),
    pickerShells: $('picker-shells'),
    pickerNotice: $('picker-notice'),
    pickerList: $('picker-list'),
    pickerNone: $('picker-none'),
    refresh: $('refresh'),
    status: $('status'),
    viewSwitch: $('view-switch'),
    viewChat: $('view-chat'),
    viewTerminal: $('view-terminal'),
    empty: $('empty'),
    screenWrap: $('screen-wrap'),
    screen: $('screen'),
    jump: $('jump'),
    requests: $('requests'),
    requestsCount: $('requests-count'),
    requestsList: $('requests-list'),
    chat: $('chat'),
    presence: $('presence'),
    chatList: $('chat-list'),
    chatState: $('chat-state'),
    interrupt: $('interrupt'),
    composer: $('composer'),
    keys: $('keys'),
    keysToggle: $('keys-toggle'),
    form: $('send-form'),
    text: $('text'),
    send: $('send'),
    sendStatus: $('send-status'),
    commandsToggle: $('commands-toggle'),
    commandPicker: $('command-picker'),
    commandSearch: $('command-search'),
    commandClose: $('command-close'),
    commandList: $('command-list'),
    commandStatus: $('command-status'),
    commandFilterAll: $('command-filter-all'),
    commandFilterCommands: $('command-filter-commands'),
    commandFilterSkills: $('command-filter-skills'),
    promptCard: $('prompt-card'),
    promptQuestion: $('prompt-question'),
    promptContext: $('prompt-context'),
    promptOptions: $('prompt-options'),
    promptStatus: $('prompt-status'),
    questionCard: $('question-card'), questionTitle: $('question-title'), questionOptions: $('question-options'), questionSubmit: $('question-submit'), questionStatus: $('question-status'),
    buildTag: $('build-tag'),
    relayOrigin: $('relay-origin'),
    chatLive: $('chat-live'),
    chatJump: $('chat-jump'),
    emptyApp: $('empty-app'),
    modelPicker: $('model-picker'),
    modelClose: $('model-close'),
    modelTitle: $('model-title'),
    modelStatus: $('model-status'),
    modelList: $('model-list'),
    modelCustom: $('model-custom'),
    modelCustomId: $('model-custom-id'),
  };

  var state = {
    targets: [],
    meshRecipient: null,
    selected: null,      // target object
    pollTimer: null,
    fastPollTimer: null,
    inFlight: false,
    targetsRequest: null,
    targetsPath: '',
    openId: null,        // the pane the URL names; null shows the list
    enteredFromList: false,
    listed: false,
    listShown: false,
    drafts: {},          // surface id → unsent text
    attention: [],       // [{surface_id, id}] of every pane
    pickerFilter: 'all',
    pickerSort: 'workspace',
    pickerItems: {},     // key → {node, ...parts}, reused across polls
    pickerOrder: '',
    pickerScroll: 0,
    sendInFlight: false,
    pendingSends: [],    // sends without an answer, one per pane, oldest first
    lastText: null,
    lastError: null,
    rowKeys: [],         // per-row render keys for incremental redraws
    rowNodes: [],
    chatNodes: {},       // entry id → {node, key} for the agent chat view
    toolNodes: {},       // tool entry id → {node, key}; shared across Activity bundles
    chatRunning: false,
    mode: 'terminal',
    keysOpen: false,
    sendStatusTimer: null,
    commandItems: [],
    commandRows: [],
    commandSelection: 0,
    commandFilter: 'all',
    commandGeneration: 0,
    commandContext: '',
    commandLoading: false,
    commandError: null,
    commandWarning: '',
    question: null, questionAnswers: {},
  };

  // ── helpers ──────────────────────────────────────────────────────────

  function setStatus(text, isError) {
    el.status.textContent = text;
    el.status.classList.toggle('error', !!isError);
  }

  // A finished status clears itself so the line stops taking composer height;
  // errors and in-progress text ("…") stay until the next action replaces them.
  function setSendStatus(text, isError) {
    el.sendStatus.textContent = text;
    el.sendStatus.classList.toggle('error', !!isError);
    if (state.sendStatusTimer) {
      window.clearTimeout(state.sendStatusTimer);
      state.sendStatusTimer = null;
    }
    if (isError || !text || /…$/.test(text)) { return; }
    state.sendStatusTimer = window.setTimeout(function () {
      state.sendStatusTimer = null;
      if (el.sendStatus.textContent === text) { el.sendStatus.textContent = ''; }
    }, 3000);
  }

  // Resizing a list clamps or strands its scroll position; a reader who was at
  // the newest output stays there.
  function keepingBottom(change) {
    var lists = [el.chatList, el.screen].filter(isAtBottom);
    change();
    lists.forEach(function (list) { list.scrollTop = list.scrollHeight; });
  }

  function fitTextarea() {
    keepingBottom(function () {
      el.text.style.height = 'auto';
      el.text.style.height = (el.text.scrollHeight + el.text.offsetHeight - el.text.clientHeight) + 'px';
    });
  }

  // iOS lays its keyboard over the page and pans the page to reveal the caret,
  // and WebKit has no `interactive-widget` to change that. Scroll events arrive
  // after the pan is on screen, so chasing it shakes the page. While a field has
  // focus the body is pinned to the visible area early enough, and the composer
  // kept high enough, that iOS has nothing to reveal.
  function followKeyboard() {
    var viewport = window.visualViewport;
    if (!viewport) { return; }
    var body = document.body;
    var agent = window.navigator.userAgent;
    var typing = false;
    var lowest = 0;
    var full = 0;
    var width = 0;
    var timer = null;

    function isField(node) {
      return !!node && (node.tagName === 'TEXTAREA' || node.tagName === 'INPUT');
    }

    function isZoomed() { return viewport.scale > 1.01; }

    function place(height, top) {
      keepingBottom(function () {
        body.style.height = height + 'px';
        body.style.top = top + 'px';
      });
    }

    function measure(open) {
      if (viewport.width !== width) {
        width = viewport.width;
        lowest = open ? viewport.height : 0;
        full = 0;
      }
      full = Math.max(full, viewport.height);
    }

    function later(ms) {
      window.clearTimeout(timer);
      timer = window.setTimeout(fit, ms);
    }

    // The keyboard drops and restores its accessory row as text is composed.
    // Holding the lowest height keeps the composer still through that.
    function fit() {
      if (!typing || isZoomed()) { return; }
      window.clearTimeout(timer);
      measure(lowest > 0);
      var spare = viewport.height - lowest;
      if (spare >= 0 && spare <= KEYBOARD_ROW_PX) {
        place(lowest, viewport.offsetTop);
        return;
      }
      if (lowest ? spare < 0 : viewport.height < full * 0.85) { lowest = viewport.height; }
      place(viewport.height, viewport.offsetTop);
    }

    body.classList.toggle('ios-chrome', /CriOS\//.test(agent));
    viewport.addEventListener('resize', fit);
    viewport.addEventListener('scroll', function () { if (typing) { later(PAN_SETTLE_MS); } });
    document.addEventListener('focusin', function (ev) {
      if (!isField(ev.target) || typing || isZoomed()) { return; }
      typing = true;
      body.classList.toggle('typing', true);
      if (!/iPhone|iPad/.test(agent)) { fit(); return; }
      measure(false);
      place(lowest || Math.round(viewport.height * KEYBOARD_OPEN_RATIO), viewport.offsetTop);
      // A hardware keyboard opens nothing, so no resize follows.
      later(KEYBOARD_OPEN_MS);
    });
    document.addEventListener('focusout', function (ev) {
      if (!typing || isField(ev.relatedTarget)) { return; }
      typing = false;
      window.clearTimeout(timer);
      keepingBottom(function () {
        body.classList.toggle('typing', false);
        body.style.height = '';
        body.style.top = '';
      });
    });
  }

  function requestId() {
    if (window.crypto && typeof window.crypto.randomUUID === 'function') {
      return window.crypto.randomUUID();
    }
    return 'r-' + Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 10);
  }

  var READ_TIMEOUT_MS = 10000;
  var SEND_TIMEOUT_MS = 10000;
  var MENU_READ_TIMEOUT_MS = 30000;
  var PENDING_SEND_LIMIT = 32;

  function api(method, path, body, timeoutMs) {
    var init = { method: method, headers: {}, credentials: 'same-origin' };
    if (body !== undefined) {
      init.headers['Content-Type'] = 'application/json';
      init.body = JSON.stringify(body);
    }
    var timer = null;
    var controller = (method === 'GET' || timeoutMs !== undefined) ? new window.AbortController() : null;
    if (controller) { init.signal = controller.signal; }
    var request = fetch(path, init).then(function (res) {
      return res.text().then(function (raw) {
        var data = null;
        try { data = raw ? JSON.parse(raw) : null; } catch (e) { data = null; }
        if (!res.ok) {
          var code = data && data.error && data.error.code ? data.error.code : ('http_' + res.status);
          var message = data && data.error && data.error.message ? trServer(data.error.message) : res.statusText;
          var err = new Error(message);
          err.status = res.status;
          err.code = code;
          throw err;
        }
        return data;
      });
    });
    if (controller) {
      var read = request;
      request = new Promise(function (resolve, reject) {
        timer = window.setTimeout(function () {
          controller.abort();
          var error = new Error(method === 'GET'
            ? tr('The connection is slow. Reconnecting.')
            : tr("Couldn't confirm the send. Send the same message again to retry."));
          error.code = method === 'GET' ? 'read_timeout' : 'send_timeout';
          reject(error);
        }, timeoutMs || READ_TIMEOUT_MS);
        read.then(resolve, reject);
      });
    }
    return request.then(function (data) {
      window.clearTimeout(timer);
      return data;
    }, function (error) {
      window.clearTimeout(timer);
      throw error;
    });
  }

  function describeError(err) {
    if (!err) { return 'error'; }
    switch (err.code) {
      case 'send_timeout': return err.message;
      case 'login_required': return tr('Not signed in: connect through Tailscale Serve');
      case 'login_not_allowed': return tr('This tailnet account is not on the allow list');
      case 'not_exposed': return tr('This pane is no longer exposed (/rc on)');
      case 'target_gone': return tr('The pane is gone');
      case 'app_unavailable': return tr("Can't reach the term-mesh app");
      case 'keys_disabled': return tr('This pane was exposed with keys=none');
      case 'key_not_allowed': return tr('Key not allowed');
      case 'mode_required': return tr('The page was updated. Reload, then send again');
      case 'invalid_mode': return tr('Unknown view mode. Reload, then send again');
      default: return (err.code ? err.code + ': ' : '') + (err.message || 'error');
    }
  }

  function isAtBottom(node) {
    return node.scrollHeight - node.scrollTop - node.clientHeight <= BOTTOM_SLACK_PX;
  }

  function isAgent(t) { return !!t && t.kind === 'agent'; }
  function isChat(t) { return !!t && t.chat_capable && state.mode === 'chat'; }
  function isCurrentTarget(t) {
    return !!t && !!state.selected && state.selected.surface_id === t.surface_id;
  }
  function isPaneReadOnly(t) {
    return !!t && t.kind === 'pane' && t.keys === 'none';
  }

  function hasTranscript(t) { return t.agent_cli === 'claude' || t.agent_cli === 'codex'; }
  function storedMode(t) {
    if (!t) { return 'terminal'; }
    var saved = readText('term-mesh-view:' + t.surface_id);
    if (saved === 'chat' && t.chat_capable) { return 'chat'; }
    if (saved === 'terminal') { return 'terminal'; }
    // A shell mirrored from a daemon can carry a transcript once a CLI runs in
    // it. Until then its chat is empty, so the terminal is what to open.
    return t.chat_capable && (t.kind !== 'pane' || hasTranscript(t)) ? 'chat' : 'terminal';
  }

  function setMode(mode) {
    var t = state.selected;
    if (!t || (mode === 'chat' && !t.chat_capable && !isAgent(t))) { return; }
    state.mode = mode;
    writeText('term-mesh-view:' + t.surface_id, state.mode);
    selectTarget(t, false);
    refreshScreen();
    refreshChat();
  }


  function paletteColor(c) {
    if (c === null || c === undefined) { return null; }
    if (typeof c === 'string') { return c; }
    if (c < 16) { return ANSI16[c]; }
    if (c < 232) {
      var n = c - 16;
      var steps = [0, 95, 135, 175, 215, 255];
      var r = steps[Math.floor(n / 36)], g = steps[Math.floor(n / 6) % 6], b = steps[n % 6];
      return 'rgb(' + r + ',' + g + ',' + b + ')';
    }
    var v = 8 + (c - 232) * 10;
    return 'rgb(' + v + ',' + v + ',' + v + ')';
  }

  // Draw styled rows into the <pre>, touching only rows whose content or
  // cursor changed: rebuilding hundreds of spans per refresh is what made
  // typing feel slow on a phone. Colors go through the CSSOM, which the
  // page's CSP allows; attribute classes carry bold/dim/italic/underline/
  // inverse. The cursor cell gets a marker.
  function renderStyled(rows, cursor, columns) {
    var columnCount = Number(columns);
    if (Number.isFinite(columnCount) && columnCount > 0) {
      var boundedColumns = Math.min(Math.floor(columnCount), 1000);
      el.screen.style.setProperty('--terminal-width', boundedColumns + 'ch');
    } else {
      el.screen.style.removeProperty('--terminal-width');
    }
    var cursorRow = cursor ? cursor.row : -1;
    for (var i = 0; i < rows.length; i++) {
      var key = JSON.stringify(rows[i]) + (i === cursorRow ? '|c' + cursor.col : '');
      if (state.rowKeys[i] === key && state.rowNodes[i]) { continue; }
      var node = buildRow(rows[i], i === cursorRow ? cursor : null, i);
      if (state.rowNodes[i]) {
        el.screen.replaceChild(node, state.rowNodes[i]);
      } else {
        el.screen.appendChild(node);
      }
      state.rowNodes[i] = node;
      state.rowKeys[i] = key;
    }
    while (state.rowNodes.length > rows.length) {
      var extra = state.rowNodes.pop();
      state.rowKeys.pop();
      if (extra.parentNode === el.screen) { el.screen.removeChild(extra); }
    }
  }

  function resetScreen() {
    el.screen.textContent = '';
    el.screen.style.removeProperty('--terminal-width');
    state.rowKeys = [];
    state.rowNodes = [];
  }

  function buildRow(spans, cursor, rowIndex) {
    var row = document.createElement('span');
    row.className = 'row';
    var col = 0;
    spans.forEach(function (s) {
      var text = s.t || '';
      var cursorHere = cursor && cursor.row === rowIndex && cursor.col >= col && cursor.col < col + text.length;
      if (cursorHere) {
        var at = cursor.col - col;
        appendSpan(row, text.slice(0, at), s, false);
        appendSpan(row, text.charAt(at) || ' ', s, true);
        appendSpan(row, text.slice(at + 1), s, false);
      } else {
        appendSpan(row, text, s, false);
      }
      col += text.length;
    });
    if (cursor && cursor.row === rowIndex && cursor.col >= col) {
      appendSpan(row, ' ', {}, true);
    }
    return row;
  }

  function appendSpan(parent, text, s, isCursor) {
    if (!text && !isCursor) { return; }
    var node = document.createElement('span');
    node.textContent = text;
    var fg = paletteColor(s.fg), bg = paletteColor(s.bg);
    if (s.inv) { var tmp = fg; fg = bg; bg = tmp; node.classList.add('inv'); }
    if (fg) { node.style.color = fg; }
    if (bg) { node.style.backgroundColor = bg; }
    if (s.b) { node.classList.add('b'); }
    if (s.d) { node.classList.add('d'); }
    if (s.i) { node.classList.add('i'); }
    if (s.u) { node.classList.add('u'); }
    if (isCursor) { node.classList.add('cursor'); }
    parent.appendChild(node);
  }

  function surfaceFromPath() {
    var m = /^\/t\/([A-Za-z0-9._-]+)\/?$/.exec(window.location.pathname);
    return m ? m[1] : null;
  }

  // ── targets ──────────────────────────────────────────────────────────

  // An open pane asks only for itself: the daemon looks up each listed pane's
  // CLI session, and this runs every two seconds.
  function loadTargets() {
    var id = state.openId;
    var path = '/api/targets' + (id ? '?surface=' + encodeURIComponent(id) : '');
    if (state.targetsRequest && state.targetsPath === path) { return state.targetsRequest; }
    state.targetsPath = path;
    var request = api('GET', path).then(function (data) {
      if (state.targetsRequest !== request) { return state.targets; }
      state.targetsRequest = null;
      var targets = (data && data.targets) || [];
      state.attention = (data && data.attention) || [];
      if (id) { applyOpenTarget(id, targets); } else { applyList(targets); }
      return state.targets;
    }, function (err) {
      if (state.targetsRequest === request) { state.targetsRequest = null; }
      throw err;
    });
    state.targetsRequest = request;
    return request;
  }

  function applyOpenTarget(id, targets) {
    var next = null;
    targets.forEach(function (t) { if (t.surface_id === id) { next = t; } });
    if (!next) {
      // Never fall over to another pane: the next message would land there.
      state.targets = state.targets.filter(function (t) { return t.surface_id !== id; });
      setPath('/', true);
      showList(tr('This pane is no longer exposed (/rc on)'));
      loadTargets().catch(function (err) { setStatus(describeError(err), true); });
      return;
    }
    var known = false;
    state.targets = state.targets.map(function (t) {
      if (t.surface_id !== id) { return t; }
      known = true;
      return next;
    });
    if (!known) { state.targets.push(next); }
    markSeen(next);
    selectTarget(next, /* fromRender */ true);
    renderBackCount();
  }

  function applyList(targets) {
    var first = !state.listed;
    state.listed = true;
    state.targets = targets;
    if (first && targets.length === 1) {
      openTarget(targets[0]);
      return;
    }
    showList();
  }

  // ── pane list ────────────────────────────────────────────────────────

  function readStore(key, fallback) {
    try { return JSON.parse(window.localStorage.getItem(key)) || fallback; }
    catch (err) { return fallback; }
  }

  // A browser with its storage full or blocked throws on access. What is kept
  // there is a convenience, so a pane must still open without it.
  function readText(key) {
    try { return window.localStorage.getItem(key); }
    catch (err) { console.warn('term-mesh: cannot read ' + key, err); return null; }
  }

  function writeText(key, value) {
    try { window.localStorage.setItem(key, value); }
    catch (err) { console.warn('term-mesh: cannot save ' + key, err); }
  }

  // A reload must not lose a draft, nor the request ID that lets the daemon
  // recognize a send whose answer never came. The tab's own storage keeps
  // them, so they are gone once the tab is closed.
  var UNSENT_KEY = 'term-mesh-unsent';

  function saveUnsent() {
    if (state.selected) { state.drafts[state.selected.surface_id] = el.text.value; }
    var drafts = {};
    Object.keys(state.drafts).forEach(function (id) {
      if (state.drafts[id]) { drafts[id] = state.drafts[id]; }
    });
    try {
      window.sessionStorage.setItem(UNSENT_KEY, JSON.stringify({ drafts: drafts, sends: state.pendingSends }));
    } catch (err) { console.warn('term-mesh: cannot save ' + UNSENT_KEY, err); }
  }

  function restoreUnsent() {
    var saved = null;
    try { saved = JSON.parse(window.sessionStorage.getItem(UNSENT_KEY)); }
    catch (err) { console.warn('term-mesh: cannot read ' + UNSENT_KEY, err); }
    if (!saved) { return; }
    var drafts = saved.drafts || {};
    Object.keys(drafts).forEach(function (id) {
      if (typeof drafts[id] === 'string') { state.drafts[id] = drafts[id]; }
    });
    state.pendingSends = (Array.isArray(saved.sends) ? saved.sends : []).filter(function (item) {
      return item && typeof item.target === 'string' && typeof item.text === 'string' &&
        typeof item.chat === 'boolean' && typeof item.id === 'string';
    });
  }

  function setPath(path, replace) {
    if (!window.history) { return; }
    if (replace && window.history.replaceState) { window.history.replaceState(null, '', path); }
    else if (window.history.pushState) { window.history.pushState(null, '', path); }
  }

  // Reading a notification here does not mark it read on the Mac, so the page
  // remembers which ones it has already shown.
  function markSeen(t) {
    if (!t.attention) { return; }
    var seen = readStore('term-mesh-seen', {});
    if (seen[t.surface_id] === t.attention.id) { return; }
    seen[t.surface_id] = t.attention.id;
    writeText('term-mesh-seen', JSON.stringify(seen));
  }

  function openTarget(t) {
    state.pickerScroll = el.pickerList.scrollTop;
    var recent = readStore('term-mesh-recent', []).filter(function (id) { return id !== t.surface_id; });
    recent.unshift(t.surface_id);
    writeText('term-mesh-recent', JSON.stringify(recent.slice(0, 10)));
    markSeen(t);
    state.openId = t.surface_id;
    state.enteredFromList = true;
    setPath('/t/' + encodeURIComponent(t.surface_id), false);
    selectTarget(t, false);
    renderBackCount();
  }

  function leaveTarget() {
    if (state.enteredFromList && window.history && window.history.back) {
      window.history.back();
      return;
    }
    setPath('/', true);
    route();
  }

  // The URL decides what is shown, so the phone's own back gesture works too.
  function route() {
    var id = surfaceFromPath();
    if (!id) {
      state.enteredFromList = false;
      showList();
      refreshNow();
      return;
    }
    state.openId = id;
    var known = null;
    state.targets.forEach(function (t) { if (t.surface_id === id) { known = t; } });
    // Until an unknown pane has loaded, nothing may be sent to the last one.
    selectTarget(known, false);
    el.picker.hidden = true;
    state.listShown = false;
    refreshNow();
  }

  function showList(notice) {
    var entering = !state.listShown;
    state.listShown = true;
    state.openId = null;
    if (state.selected || entering) { selectTarget(null, true); }
    var any = state.targets.length > 0;
    el.empty.hidden = any || !state.listed;
    el.picker.hidden = !any && !notice;
    if (entering || notice) {
      el.pickerNotice.textContent = notice || '';
      el.pickerNotice.hidden = !notice;
    }
    setStatus(any ? tr('Panes') : tr('no exposed panes'));
    renderPicker();
    if (entering) { el.pickerList.scrollTop = state.pickerScroll; }
  }

  var AGENT_CLIS = ['claude', 'codex', 'cursor', 'agy', 'kiro', 'gemini', 'opencode'];
  function isAgentPane(t) { return t.kind !== 'pane' || AGENT_CLIS.indexOf(t.agent_cli) !== -1; }

  function shortPath(path) {
    var parts = String(path || '').split('/').filter(Boolean);
    return parts.length > 2 ? '…/' + parts.slice(-2).join('/') : String(path || '');
  }

  function hostOf(t) { return t.remote_pane && !t.this_host ? t.relay_host || tr('another Mac') : ''; }

  // An agent pane can keep the shell's title, or none, while its CLI has named
  // the conversation.
  function targetName(t) { return (!t.custom_title && t.session_name) || t.title || t.agent_name || shortPath(t.cwd) || t.surface_id.slice(0, 8); }

  function targetPlace(t) {
    var bits = [];
    if (t.kind === 'leader') { bits.push(tr('leader')); }
    if (t.agent_name) { bits.push(t.agent_name + (t.team_name ? ' @ ' + t.team_name : '')); }
    bits.push(hostOf(t), shortPath(t.cwd));
    if (t.keys === 'none') { bits.push(tr('read only')); }
    var name = targetName(t);
    return bits.filter(function (bit) { return bit && bit !== name; }).join(' · ');
  }

  // The daemon names no project for a folder outside a repository, or for one
  // that only another Mac has.
  function projectOf(t) { return t.project || String(t.cwd || '').split('/').filter(Boolean).pop() || ''; }

  function compareText(a, b) { return a.localeCompare(b, undefined, { numeric: true, sensitivity: 'base' }); }
  function byName(a, b) { return compareText(targetName(a), targetName(b)); }

  function answeredAt(t) { return Date.parse((t.activity || {}).answered_at) || 0; }

  function groupBy(targets, idOf, titleOf) {
    var groups = [];
    var byId = {};
    targets.forEach(function (t) {
      var id = idOf(t);
      if (!byId[id]) {
        byId[id] = { id: id, title: titleOf(t) || tr('Other panes'), targets: [] };
        groups.push(byId[id]);
      }
      byId[id].targets.push(t);
    });
    return groups;
  }

  // Each order returns the sections of the list; `inWorkspace` rows leave the
  // workspace out because the heading above them names it.
  var PICKER_SORTS = {
    workspace: function (targets) {
      return groupBy(targets, function (t) { return 'ws:' + (t.workspace_id || ''); }, function (t) { return t.workspace_title; })
        .map(function (g) { g.inWorkspace = true; return g; });
    },
    // A working agent answers every few seconds. Ordering those by name keeps
    // a row from moving away under the finger.
    activity: function (targets) {
      function inState(name) {
        return function (t) { return isAgentPane(t) && (t.activity || {}).state === name; };
      }
      var working = targets.filter(inState('working')).sort(byName);
      var waiting = targets.filter(inState('waiting')).sort(byName);
      var shells = targets.filter(function (t) { return !isAgentPane(t); }).sort(byName);
      var rest = targets.filter(function (t) { return working.concat(waiting, shells).indexOf(t) === -1; });
      rest.sort(function (a, b) { return answeredAt(b) - answeredAt(a) || byName(a, b); });
      return [
        { id: 'input', title: tr('Waiting for input'), targets: waiting },
        { id: 'working', title: tr('Working'), targets: working },
        { id: 'answered', title: tr('Last answered'), targets: rest },
        { id: 'shells', title: tr('Shells'), targets: shells }
      ];
    },
    project: function (targets) {
      return groupBy(targets.slice().sort(byName), function (t) { return 'project:' + projectOf(t); }, projectOf)
        .sort(function (a, b) {
          return (a.id === 'project:') - (b.id === 'project:') || compareText(a.title, b.title);
        });
    },
    name: function (targets) {
      return [{ id: 'name', title: tr('All panes'), targets: targets.slice().sort(byName) }];
    }
  };

  function matchesSearch(t, words) {
    var text = [t.title, t.session_name, t.cwd, t.project, t.workspace_title, hostOf(t), t.agent_cli, t.agent_name, t.team_name]
      .join(' ').toLowerCase();
    return words.every(function (word) { return text.indexOf(word) !== -1; });
  }

  function renderPicker() {
    var words = String(el.pickerSearch.value || '').toLowerCase().split(/\s+/).filter(Boolean);
    var found = state.targets.filter(function (t) { return matchesSearch(t, words); });
    var agents = found.filter(isAgentPane);
    var filters = [
      [el.pickerAll, 'all', 'All {n}', found],
      [el.pickerAgents, 'agents', 'Agents {n}', agents],
      [el.pickerShells, 'shells', 'Shells {n}', found.filter(function (t) { return !isAgentPane(t); })]
    ];
    var shown = found;
    filters.forEach(function (f) {
      f[0].textContent = tr(f[2], { n: f[3].length });
      f[0].setAttribute('aria-pressed', String(state.pickerFilter === f[1]));
      if (state.pickerFilter === f[1]) { shown = f[3]; }
    });

    var seen = readStore('term-mesh-seen', {});
    var waiting = shown.filter(function (t) { return t.attention && seen[t.surface_id] !== t.attention.id; });
    var rest = shown.filter(function (t) { return waiting.indexOf(t) === -1; });
    var items = [];
    function section(key, title, targets, inWorkspace) {
      if (!targets.length) { return; }
      items.push(pickerHeading(key, title));
      targets.forEach(function (t) { items.push(pickerRow(key, t, !inWorkspace)); });
    }
    section('waiting', tr('Needs attention'), waiting, false);
    // Repeats rows of the groups below, which a short list has no need for,
    // and an order by activity already leads with what matters.
    if (!words.length && state.pickerFilter === 'all' && state.targets.length > 8 && state.pickerSort !== 'activity') {
      var recent = readStore('term-mesh-recent', []).map(function (id) {
        return rest.filter(function (t) { return t.surface_id === id; })[0];
      }).filter(Boolean).slice(0, 3);
      section('recent', tr('Recent'), recent, false);
    }
    PICKER_SORTS[state.pickerSort](rest).forEach(function (g) { section(g.id, g.title, g.targets, g.inWorkspace); });

    // Nodes are reused and moved only when the order changes: replacing a row
    // between touch and click would swallow the tap.
    var order = items.map(function (item) { return item.key; }).join('\n');
    if (order !== state.pickerOrder) {
      var top = el.pickerList.scrollTop;
      el.pickerList.textContent = '';
      var kept = {};
      items.forEach(function (item) {
        kept[item.key] = item;
        el.pickerList.appendChild(item.node);
      });
      state.pickerItems = kept;
      state.pickerOrder = order;
      el.pickerList.scrollTop = top;
    }
    el.pickerNone.hidden = shown.length > 0 || !state.targets.length;
  }

  function setText(node, text) {
    if (node.textContent !== text) { node.textContent = text; }
    node.hidden = !text;
  }

  function pickerHeading(section, title) {
    var key = 'h|' + section;
    var item = state.pickerItems[key];
    if (!item) {
      item = { key: key, node: document.createElement('h2') };
      item.node.className = 'picker-heading';
    }
    setText(item.node, title);
    return item;
  }

  function pickerRow(section, t, showWorkspace) {
    var key = 'r|' + section + '|' + t.surface_id;
    var item = state.pickerItems[key];
    if (!item) {
      item = { key: key, node: document.createElement('button') };
      item.node.type = 'button';
      item.node.className = 'picker-row';
      ['cli', 'name', 'place', 'note', 'when'].forEach(function (part) {
        item[part] = document.createElement('span');
        item[part].className = 'picker-' + part;
        item.node.appendChild(item[part]);
      });
      item.node.addEventListener('click', function () { openTarget(item.target); });
    }
    item.target = t;
    setText(item.cli, t.agent_cli || (t.kind === 'pane' ? tr('shell') : tr('Agent')));
    item.cli.classList.toggle('is-agent', isAgentPane(t));
    setText(item.name, targetName(t));
    setText(item.place, [showWorkspace && t.workspace_title, targetPlace(t)].filter(Boolean).join(' · '));
    setText(item.note, section === 'waiting' ? t.attention.text : '');
    var activity = t.activity || {};
    item.node.classList.toggle('is-working', activity.state === 'working');
    setText(item.when, [
      activity.state === 'working' ? tr('Working') : activity.state === 'waiting' ? tr('Waiting for input') : '',
      activity.answered_at ? shortTime(activity.answered_at) : ''
    ].filter(Boolean).join(' · '));
    return item;
  }

  function renderBackCount() {
    var seen = readStore('term-mesh-seen', {});
    var n = state.attention.filter(function (a) {
      return a.surface_id !== state.openId && seen[a.surface_id] !== a.id;
    }).length;
    el.backCount.textContent = String(n);
    el.backCount.hidden = n === 0;
    el.back.setAttribute('aria-label', n ? tr('All panes, {n} waiting', { n: n }) : tr('All panes'));
  }

  function renderRelayOrigin(t) {
    var recipient = state.meshRecipient;
    if (isAgent(t) && recipient && recipient.surface_id === t.surface_id) {
      el.relayOrigin.textContent = tr('Recipient host: {host}', { host: recipient.host });
      el.relayOrigin.hidden = false;
    } else if (t && t.remote_pane && !t.this_host) {
      el.relayOrigin.textContent = tr('Mobile gateway: {gateway} · actual terminal: {host} (relay)', {
        gateway: window.location.hostname,
        host: t.relay_host || tr('another Mac')
      });
      el.relayOrigin.hidden = false;
    } else {
      el.relayOrigin.hidden = true;
    }
  }

  function selectTarget(t, fromRender) {
    var changed = !state.selected || !t || state.selected.surface_id !== t.surface_id;
    var capabilityChanged = !!(state.selected && state.selected.chat_capable) !== !!(t && t.chat_capable);
    if (changed) {
      if (state.selected) { state.drafts[state.selected.surface_id] = el.text.value; }
      el.text.value = (t && state.drafts[t.surface_id]) || '';
      fitTextarea();
      setSendStatus('');
    }
    state.selected = t || null;
    el.back.hidden = !t;
    el.brand.hidden = !!t;
    el.sessionTitle.hidden = !t;
    el.sessionName.textContent = t ? targetName(t) : '';
    el.sessionPlace.textContent = t ? [t.workspace_title, targetPlace(t)].filter(Boolean).join(' · ') : '';
    if (t) { el.picker.hidden = true; state.listShown = false; }
    var has = !!t;
    if (changed || capabilityChanged) { state.mode = storedMode(t); }
    if (changed) { hidePrompt(); closeModelPicker(); }
    var agent = isChat(t);
    var commandContext = t ? [t.surface_id, t.agent_cli, t.cwd, t.kind].join('|') : '';
    var supportsCommands = agent && !isPaneReadOnly(t) && (t.agent_cli === 'claude' || t.agent_cli === 'codex');
    el.commandsToggle.hidden = !supportsCommands;
    if (!supportsCommands || state.commandContext !== commandContext) {
      closeCommandPicker(false);
      state.commandContext = commandContext;
      state.commandItems = [];
    }
    el.empty.hidden = true;
    el.screenWrap.hidden = !has || agent;
    el.chat.hidden = !agent;
    var paneReadOnly = isPaneReadOnly(t);
    el.composer.hidden = !has || paneReadOnly;
    el.requests.hidden = !(has && t.kind === 'leader');
    var keysAvailable = has && !isAgent(t) && !agent && t.keys !== 'none';
    el.keysToggle.hidden = !keysAvailable;
    el.keys.hidden = !keysAvailable || !state.keysOpen;
    el.viewSwitch.hidden = !has || !t.chat_capable;
    el.viewChat.disabled = !has || !t.chat_capable;
    el.viewChat.setAttribute('aria-pressed', String(agent));
    el.viewTerminal.setAttribute('aria-pressed', String(!agent));
    document.body.classList.toggle('chat-mode', agent);
    el.interrupt.hidden = !agent || !state.chatRunning || paneReadOnly;
    // The session identity used to sit in a heading strip of its own; it is
    // the title plus this dot now, so the bar is the only chrome above
    // the transcript.
    el.presence.hidden = !agent;
    if (changed) {
      state.meshRecipient = null;
      if (isAgent(t)) {
        api('GET', '/api/targets/' + encodeURIComponent(t.surface_id) + '/recipient')
          .then(function (data) {
            if (!isCurrentTarget(t) || !data || !data.host) { return; }
            state.meshRecipient = { surface_id: t.surface_id, host: data.host };
            renderRelayOrigin(state.selected);
          })
          .catch(function () {});
      }
    }
    renderRelayOrigin(t);
    if (agent) {
      var chatName = t.agent_name || t.agent_cli || 'agent';
      setStatus(tr('chat') + ' · ' + chatName + (t.team_name ? ' @ ' + t.team_name : ''));
      el.text.placeholder = tr('Message to {name}…', { name: chatName });
      if (paneReadOnly) { setStatus(tr('chat transcript · read only (keys=none)')); }
    } else if (has) {
      setStatus(t.kind === 'leader' ? tr('leader') + ' · ' + (t.team_name || '') : (t.agent_cli || 'pane') + ' · ' + (t.cwd || ''));
      el.text.placeholder = tr('Message…');
      if (paneReadOnly) { setStatus(tr('terminal · read only (keys=none)')); }
    }
    if (changed || capabilityChanged) {
      state.lastText = null;
      resetScreen();
      resetChat();
      el.requestsList.textContent = '';
      el.requestsCount.textContent = '';
      if (!fromRender) { refreshNow(); }
    }
  }

  // ── screen ───────────────────────────────────────────────────────────

  // ── agent chat ───────────────────────────────────────────────────────

  function resetChat() {
    el.chatList.textContent = '';
    state.chatNodes = {};
    state.toolNodes = {};
    state.chatRunning = false;
    el.chatState.classList.toggle('is-working', false);
    el.chatState.textContent = '';
    el.interrupt.hidden = true;
  }

  // Folds runs of 2+ consecutive `tool` entries into one `activity` bundle,
  // bounded by `turn_ended`. The turn's duration is shown on the bundle only
  // when that turn produced exactly one: a `said`/`answered`/`thought` in the
  // middle splits the run, and two bundles each labelled with the whole turn's
  // time read as if they summed to it. A lone tool entry is left unwrapped —
  // it already reads fine on its own, and wrapping it would add a second
  // disclosure layer.
  function groupChatEntries(entries) {
    var items = [];
    var pending = null;
    var openGroups = [];
    function flushPending() {
      if (!pending) { return; }
      if (pending.tools.length === 1) {
        items.push(pending.tools[0]);
      } else {
        items.push(pending);
        openGroups.push(pending);
      }
      pending = null;
    }
    entries.forEach(function (e) {
      if (e.kind === 'tool') {
        if (!pending) { pending = { kind: 'activity', id: 'activity:' + e.id, tools: [] }; }
        pending.tools.push(e);
        return;
      }
      flushPending();
      if (e.kind === 'turn_ended') {
        if (openGroups.length === 1) { openGroups[0].turnEnd = e; }
        openGroups = [];
      }
      items.push(e);
    });
    flushPending();
    return items;
  }

  // The CLI log dates every line. Only the last answer of a finished turn
  // shows its time; the lines before it are progress, seconds apart.
  function markFinalAnswers(entries, inFlight) {
    var last = null;
    entries.forEach(function (e) {
      if (e.kind === 'answered') {
        e.final = false;
        last = e;
      } else if (last && (e.kind === 'said' || e.kind === 'notice')) {
        last.final = true;
        last = null;
      }
    });
    if (last) { last.final = !inFlight; }
  }

  // Today needs no date; the row has little width to spare.
  function shortTime(when) {
    var date = new Date(when);
    if (isNaN(date.getTime())) { return ''; }
    if (date.toDateString() !== new Date().toDateString()) { return dateTime(when); }
    return date.toLocaleTimeString(navigatorLanguage || undefined, { hour: 'numeric', minute: '2-digit' });
  }

  function dateTime(when) {
    var date = new Date(when);
    if (isNaN(date.getTime())) { return ''; }
    var parts = { month: 'short', day: 'numeric', weekday: 'short', hour: 'numeric', minute: '2-digit' };
    if (date.getFullYear() !== new Date().getFullYear()) { parts.year = 'numeric'; }
    return date.toLocaleString(navigatorLanguage || undefined, parts);
  }

  function buildActivity(group) {
    var tools = group.tools;
    var running = tools.some(function (t) { return t.running; });
    var failedTool = null;
    var failedCount = 0;
    for (var i = 0; i < tools.length; i++) {
      if (tools[i].failed) {
        failedCount += 1;
        if (!failedTool) { failedTool = tools[i]; }
      }
    }
    var failed = !!failedTool;
    var node = document.createElement('details');
    node.className = 'tool activity' + (running ? ' running' : '') + (failed ? ' failed' : '');
    var summary = document.createElement('summary');
    var marker = document.createElement('span'); marker.className = 'tool-marker'; marker.setAttribute('aria-hidden', 'true');
    var body = document.createElement('span'); body.className = 'tool-summary-body';
    var name = document.createElement('span'); name.className = 'tool-name'; name.textContent = tr('Activity');
    var head = document.createElement('span'); head.className = 'tool-head';
    var count = tools.length;
    var bits = [tr(count === 1 ? '{n} command' : '{n} commands', { n: count })];
    if (group.turnEnd && group.turnEnd.duration) { bits.push(Math.round(group.turnEnd.duration) + 's'); }
    head.textContent = bits.join(' · ');
    var stateLabel = document.createElement('span'); stateLabel.className = 'tool-state';
    // An agent usually keeps working after a command fails, so a bundle can be
    // running and failed at once; "Failed" alone would read as finished.
    if (running) {
      stateLabel.textContent = failedCount ? tr('Running · {n} failed', { n: failedCount }) : tr('Running');
    } else {
      stateLabel.textContent = failedCount > 1 ? tr('{n} failed', { n: failedCount }) : tr(failed ? 'Failed' : 'Done');
    }
    body.appendChild(name); body.appendChild(head);
    summary.appendChild(marker); summary.appendChild(body); summary.appendChild(stateLabel);
    if (failed) {
      var errText = (failedTool.headline || '').replace(/\s+/g, ' ').trim();
      var err = document.createElement('span'); err.className = 'tool-change';
      err.textContent = errText
        ? tr('{tool} failed: {error}', { tool: toolLabel(failedTool.name), error: errText.slice(0, 80) })
        : tr('{tool} failed', { tool: toolLabel(failedTool.name) });
      body.appendChild(err);
    }
    node.appendChild(summary);
    var list = document.createElement('div');
    list.style.borderTop = '1px solid var(--line-soft)';
    list.style.padding = '8px';
    list.style.display = 'flex';
    list.style.flexDirection = 'column';
    list.style.gap = '6px';
    tools.forEach(function (t) {
      var cached = state.toolNodes[t.id];
      var key = JSON.stringify(t);
      var toolNode;
      if (cached && cached.key === key) {
        toolNode = cached.node;
      } else {
        toolNode = buildEntry(t);
        if (cached && cached.node.open) { toolNode.open = true; }
      }
      state.toolNodes[t.id] = { node: toolNode, key: key };
      list.appendChild(toolNode);
    });
    node.appendChild(list);
    return node;
  }

  function buildEntry(e) {
    var node;
    if (e.kind === 'activity') { return buildActivity(e); }
    if (e.kind === 'tool') {
      node = document.createElement('details');
      node.className = 'tool' + (e.running ? ' running' : '') + (e.failed ? ' failed' : '');
      var summary = document.createElement('summary');
      var marker = document.createElement('span'); marker.className = 'tool-marker'; marker.setAttribute('aria-hidden', 'true');
      var body = document.createElement('span'); body.className = 'tool-summary-body';
      var name = document.createElement('span'); name.className = 'tool-name'; name.textContent = toolLabel(e.name);
      var head = document.createElement('span'); head.className = 'tool-head'; head.textContent = toolSummary(e);
      var stateLabel = document.createElement('span'); stateLabel.className = 'tool-state';
      stateLabel.textContent = tr(e.failed ? 'Failed' : (e.running ? 'Running' : 'Done'));
      body.appendChild(name); body.appendChild(head);
      summary.appendChild(marker); summary.appendChild(body); summary.appendChild(stateLabel);
      if (e.change) {
        var ch = document.createElement('span'); ch.className = 'tool-change';
        var add = document.createElement('span'); add.className = 'add'; add.textContent = '+' + (e.change.added || 0);
        var del = document.createElement('span'); del.className = 'del'; del.textContent = ' −' + (e.change.removed || 0);
        ch.appendChild(document.createTextNode((e.change.path || '') + ' ')); ch.appendChild(add); ch.appendChild(del);
        body.appendChild(ch);
      }
      node.appendChild(summary);
      var details = document.createElement('div'); details.className = 'tool-details';
      if (e.headline) {
        var commandLabel = document.createElement('div'); commandLabel.className = 'tool-section-label'; commandLabel.textContent = tr(e.name === 'exec' ? 'Command' : 'Input');
        var command = document.createElement('pre'); command.className = 'tool-command'; appendLinked(command, e.headline);
        details.appendChild(commandLabel); details.appendChild(command);
      }
      if (e.result) {
        var resultLabel = document.createElement('div'); resultLabel.className = 'tool-section-label'; resultLabel.textContent = tr('Output');
        var pre = document.createElement('pre'); pre.className = 'tool-output'; appendLinked(pre, e.result);
        details.appendChild(resultLabel); details.appendChild(pre);
      }
      if (details.childNodes.length) { node.appendChild(details); }
      return node;
    }
    node = document.createElement('article');
    if (e.kind === 'said') {
      node.className = 'msg said' + (e.speaker === 'leader' ? ' leader' : '');
      appendMessage(node, tr(e.speaker === 'leader' ? 'Leader' : 'You'), e.text || '');
    } else if (e.kind === 'answered') {
      node.className = 'msg answered'; appendMessage(node, tr('Agent'), e.text || '', true);
      var stamp = e.final && e.at ? dateTime(e.at) : '';
      if (stamp) {
        var time = document.createElement('time'); time.className = 'msg-time';
        time.setAttribute('datetime', e.at); time.textContent = stamp;
        node.appendChild(time);
      }
    } else if (e.kind === 'thought') {
      node.className = 'msg thought'; appendLinked(node, (e.text || '').slice(0, 400));
    } else if (e.kind === 'turn_ended') {
      node.className = 'msg turn' + (e.failed ? ' failed' : '');
      var bits = [tr(e.failed ? 'failed' : 'done')];
      if (e.duration) { bits.push(Math.round(e.duration) + 's'); }
      if (e.cost) { bits.push('$' + Number(e.cost).toFixed(3)); }
      if (e.tokens_in || e.tokens_out) { bits.push('↑' + (e.tokens_in || 0) + ' ↓' + (e.tokens_out || 0)); }
      if (e.completed_at) { bits.push(dateTime(e.completed_at * 1000)); }
      node.textContent = bits.join(' · ');
    } else {
      node.className = 'msg notice'; appendLinked(node, e.text || '');
    }
    return node;
  }

  function appendMessage(node, label, text, markdown) {
    var role = document.createElement('span'); role.className = 'msg-role'; role.textContent = label;
    var content = document.createElement('span'); content.className = 'msg-content';
    if (markdown) {
      content.className += ' md';
      renderMarkdown(content, text || '');
    } else {
      appendLinked(content, text);
    }
    node.appendChild(role); node.appendChild(content);
  }

  // ── markdown ─────────────────────────────────────────────────────────
  //
  // Agent answers are written in markdown, and a phone showed them raw:
  // pipe-fenced tables and ``` blocks as literal characters. The page's CSP
  // is `default-src 'none'` with no inline anything, so a parser library is
  // out — and innerHTML is out regardless, since this text is model output.
  // Every node below is created and filled through textContent, which makes
  // markup impossible by construction. Anything the grammar does not
  // recognise stays literal text, so an unsupported construct degrades to
  // what the page showed before rather than disappearing.

  var MD_FENCE = /^\s*```(\S*)\s*$/;
  var MD_FENCE_END = /^\s*```\s*$/;
  var MD_HEADING = /^(#{1,6})\s+(.*)$/;
  var MD_RULE = /^\s*(?:-{3,}|_{3,}|\*{3,})\s*$/;
  var MD_QUOTE = /^\s*>\s?(.*)$/;
  var MD_ITEM = /^(\s*)(?:([-*+])|(\d{1,9})[.)])\s+(.*)$/;
  // One alternation per inline form. Code comes first: its body must stay
  // literal, so nothing inside a span may be re-scanned for emphasis.
  var MD_INLINE = /`([^`]+)`|\*\*([\s\S]+?)\*\*|__([\s\S]+?)__|\*([^*\n]+)\*|_([^_\n]+)_|~~([\s\S]+?)~~|\[([^\]\n]+)\]\(([^()\s]+)\)|(https?:\/\/[!#$%&'()*+,\-.\/0-9:;=?@A-Z\[\]_a-z~]+)/i;

  // Selecting text inside a horizontally scrolling block on a phone is close
  // to impossible, so code gets a copy button where the clipboard is usable.
  function codeBlock(pre, text) {
    if (!window.navigator || !window.navigator.clipboard) { return pre; }
    var wrap = document.createElement('div');
    wrap.className = 'md-code-wrap';
    var copy = document.createElement('button');
    copy.type = 'button';
    copy.className = 'md-code-copy';
    copy.textContent = tr('Copy');
    copy.addEventListener('click', function () {
      window.navigator.clipboard.writeText(text).then(function () {
        copy.textContent = tr('Copied');
        window.setTimeout(function () { copy.textContent = tr('Copy'); }, COPIED_MS);
      }, function () { copy.textContent = tr('Copy failed'); });
    });
    wrap.appendChild(pre);
    wrap.appendChild(copy);
    return wrap;
  }

  function isTableRow(line) { return /^\s*\|.*\|\s*$/.test(line); }
  function isTableDelimiter(line) { return /^\s*\|(?:\s*:?-+:?\s*\|)+\s*$/.test(line); }

  function splitRow(line) {
    return line.trim().replace(/^\|/, '').replace(/\|$/, '').split('|').map(function (cell) {
      return cell.trim();
    });
  }

  function columnAlign(line) {
    return splitRow(line).map(function (cell) {
      var left = cell.charAt(0) === ':';
      var right = cell.charAt(cell.length - 1) === ':';
      if (left && right) { return 'center'; }
      if (right) { return 'right'; }
      return '';
    });
  }

  function buildLink(label, href) {
    // Only the two schemes the listener itself speaks; anything else keeps
    // its target visible as text instead of becoming a clickable unknown.
    if (!/^https?:\/\//i.test(href) || opensThePhone(href)) {
      var plain = document.createElement('span');
      plain.textContent = label + ' (' + href + ')';
      return plain;
    }
    var a = document.createElement('a');
    a.className = 'md-link';
    a.href = href;
    a.target = '_blank';
    a.rel = 'noopener noreferrer';
    a.textContent = label;
    return a;
  }

  // ASCII only, so a Korean particle written right after a URL stays out of it.
  var URL_RUN = /https?:\/\/[!#$%&'()*+,\-.\/0-9:;=?@A-Z\[\]_a-z~]+/i;

  // Loopback names the pane's machine, and on the phone it would open the
  // phone itself. The parser folds spellings such as 127.1 into one form.
  function opensThePhone(url) {
    try {
      return /^(?:(?:.+\.)?localhost\.?|127(?:\.\d+){3}|0\.0\.0\.0|\[::1?\])$/.test(new URL(url).hostname);
    } catch (_) {
      return true;
    }
  }

  // Drops what belongs to the sentence or the markdown around the URL: closing
  // punctuation, and a bracket that the URL itself did not open.
  function trimUrl(url) {
    var extra = {
      ')': url.split(')').length - url.split('(').length,
      ']': url.split(']').length - url.split('[').length
    };
    var end = url.length;
    for (; end > 0; end--) {
      var last = url.charAt(end - 1);
      if (last in extra) {
        if (extra[last] <= 0) { break; }
        extra[last]--;
      } else if (!/[.,;:!?'*_~]/.test(last)) {
        break;
      }
    }
    return url.slice(0, end);
  }

  function appendUrl(parent, url) {
    parent.appendChild(opensThePhone(url) ? document.createTextNode(url) : buildLink(url, url));
  }

  // Literal text whose URLs can be tapped: code, command output, messages.
  function appendLinked(parent, text) {
    var rest = String(text);
    var m;
    while ((m = URL_RUN.exec(rest))) {
      if (m.index) { parent.appendChild(document.createTextNode(rest.slice(0, m.index))); }
      var url = trimUrl(m[0]);
      appendUrl(parent, url);
      rest = rest.slice(m.index + url.length);
    }
    if (rest) { parent.appendChild(document.createTextNode(rest)); }
  }

  function renderInline(parent, text) {
    var rest = String(text);
    while (rest) {
      var m = MD_INLINE.exec(rest);
      if (!m) { parent.appendChild(document.createTextNode(rest)); return; }
      if (m.index) { parent.appendChild(document.createTextNode(rest.slice(0, m.index))); }
      var length = m[0].length;
      if (m[1] !== undefined) {
        var code = document.createElement('code');
        code.className = 'md-code-inline';
        appendLinked(code, m[1]);
        parent.appendChild(code);
      } else if (m[2] !== undefined || m[3] !== undefined) {
        var strong = document.createElement('strong');
        renderInline(strong, m[2] !== undefined ? m[2] : m[3]);
        parent.appendChild(strong);
      } else if (m[4] !== undefined || m[5] !== undefined) {
        var em = document.createElement('em');
        renderInline(em, m[4] !== undefined ? m[4] : m[5]);
        parent.appendChild(em);
      } else if (m[6] !== undefined) {
        var del = document.createElement('del');
        renderInline(del, m[6]);
        parent.appendChild(del);
      } else if (m[7] !== undefined) {
        parent.appendChild(buildLink(m[7], m[8]));
      } else {
        var url = trimUrl(m[9]);
        appendUrl(parent, url);
        length = url.length;
      }
      rest = rest.slice(m.index + length);
    }
  }

  function buildTable(rows, align) {
    // The wrapper is what scrolls: a wide table must never widen the page.
    var wrap = document.createElement('div');
    wrap.className = 'md-table-wrap';
    var table = document.createElement('table');
    table.className = 'md-table';
    var head = document.createElement('thead');
    var headRow = document.createElement('tr');
    rows[0].forEach(function (cell, i) {
      var th = document.createElement('th');
      if (align[i]) { th.style.textAlign = align[i]; }
      renderInline(th, cell);
      headRow.appendChild(th);
    });
    head.appendChild(headRow);
    table.appendChild(head);
    var body = document.createElement('tbody');
    rows.slice(1).forEach(function (cells) {
      var tr = document.createElement('tr');
      for (var i = 0; i < rows[0].length; i++) {
        var td = document.createElement('td');
        if (align[i]) { td.style.textAlign = align[i]; }
        renderInline(td, cells[i] || '');
        tr.appendChild(td);
      }
      body.appendChild(tr);
    });
    table.appendChild(body);
    wrap.appendChild(table);
    return wrap;
  }

  function startsBlock(line, next) {
    return MD_FENCE.test(line) || MD_HEADING.test(line) || MD_RULE.test(line)
      || MD_QUOTE.test(line) || MD_ITEM.test(line)
      || (isTableRow(line) && isTableDelimiter(next || ''));
  }

  function renderMarkdown(parent, text) {
    var lines = String(text).replace(/\r\n?/g, '\n').split('\n');
    var i = 0;
    while (i < lines.length) {
      var line = lines[i];
      if (!line.trim()) { i++; continue; }

      var fence = MD_FENCE.exec(line);
      if (fence) {
        var body = [];
        i++;
        while (i < lines.length && !MD_FENCE_END.test(lines[i])) { body.push(lines[i]); i++; }
        i++;
        var pre = document.createElement('pre');
        pre.className = 'md-code';
        if (fence[1]) { pre.setAttribute('data-lang', fence[1]); }
        appendLinked(pre, body.join('\n'));
        parent.appendChild(codeBlock(pre, body.join('\n')));
        continue;
      }

      if (isTableRow(line) && isTableDelimiter(lines[i + 1] || '')) {
        var align = columnAlign(lines[i + 1]);
        var rows = [splitRow(line)];
        i += 2;
        while (i < lines.length && isTableRow(lines[i])) { rows.push(splitRow(lines[i])); i++; }
        parent.appendChild(buildTable(rows, align));
        continue;
      }

      var heading = MD_HEADING.exec(line);
      if (heading) {
        var h = document.createElement('div');
        h.className = 'md-h md-h' + Math.min(heading[1].length, 4);
        renderInline(h, heading[2]);
        parent.appendChild(h);
        i++;
        continue;
      }

      if (MD_RULE.test(line)) {
        var rule = document.createElement('hr');
        rule.className = 'md-rule';
        parent.appendChild(rule);
        i++;
        continue;
      }

      if (MD_QUOTE.test(line)) {
        var quoted = [];
        while (i < lines.length && MD_QUOTE.test(lines[i])) {
          quoted.push(MD_QUOTE.exec(lines[i])[1]);
          i++;
        }
        var quote = document.createElement('blockquote');
        quote.className = 'md-quote';
        renderMarkdown(quote, quoted.join('\n'));
        parent.appendChild(quote);
        continue;
      }

      if (MD_ITEM.test(line)) {
        var ordered = !!MD_ITEM.exec(line)[3];
        var items = [];
        while (i < lines.length && MD_ITEM.test(lines[i])) {
          var item = MD_ITEM.exec(lines[i]);
          items.push({ depth: Math.min(Math.floor(item[1].length / 2), 3), text: item[4] });
          i++;
          // A wrapped item continues on indented lines that start no block.
          while (i < lines.length && lines[i].trim() && /^\s{2,}/.test(lines[i])
                 && !startsBlock(lines[i], lines[i + 1])) {
            items[items.length - 1].text += ' ' + lines[i].trim();
            i++;
          }
        }
        var list = document.createElement(ordered ? 'ol' : 'ul');
        list.className = 'md-list';
        items.forEach(function (entry) {
          var li = document.createElement('li');
          if (entry.depth) { li.className = 'md-indent-' + entry.depth; }
          renderInline(li, entry.text);
          list.appendChild(li);
        });
        parent.appendChild(list);
        continue;
      }

      var paragraph = [];
      while (i < lines.length && lines[i].trim() && !startsBlock(lines[i], lines[i + 1])) {
        paragraph.push(lines[i]);
        i++;
      }
      var p = document.createElement('p');
      p.className = 'md-p';
      renderInline(p, paragraph.join('\n'));
      parent.appendChild(p);
    }
  }

  function toolLabel(name) {
    if (name === 'exec') { return tr('Command'); }
    if (name === 'apply_patch') { return tr('Edit'); }
    return name || tr('Tool');
  }

  function toolSummary(e) {
    var raw = (e.headline || '').replace(/\s+/g, ' ').trim();
    if (!raw) { return tr(e.running ? 'In progress' : 'Completed'); }
    if (e.name === 'exec') {
      var count = (raw.match(/tools.exec_command/g) || []).length;
      if (count > 1) { return tr('Ran {n} commands', { n: count }); }
      return tr('Ran command');
    }
    return raw.slice(0, 88);
  }

  function compactPath(path) {
    var parts = String(path).split('/').filter(Boolean);
    if (parts.length < 2) { return path; }
    return '…/' + parts.slice(-2).join('/');
  }

  // Entries carry stable ids; answers stream and tool rows close in place,
  // so each entry is re-rendered only when its serialized form changes.
  function renderChat(data) {
    var entries = (data && data.entries) || [];
    markFinalAnswers(entries, !!(data && (data.in_flight || data.thinking)));
    var items = groupChatEntries(entries);
    var stick = isAtBottom(el.chatList);
    var grew = false;
    var seen = {};
    var seenTools = {};
    var prev = null;
    el.chatList.classList.toggle('empty', items.length === 0);
    el.chatList.setAttribute('data-empty', items.length ? '' : tr('No conversation yet'));
    function entryId(e) { return e.id || (e.kind + ':' + (e.text || e.headline || '')); }
    items.forEach(function (e) {
      seen[entryId(e)] = true;
      if (e.kind === 'activity') { e.tools.forEach(function (t) { seenTools[t.id] = true; }); }
    });
    // Before the rest is placed, so that the entries that stay need no move.
    Object.keys(state.chatNodes).forEach(function (id) {
      if (!seen[id]) {
        var gone = state.chatNodes[id].node;
        if (gone.parentNode === el.chatList) { el.chatList.removeChild(gone); }
        delete state.chatNodes[id];
      }
    });
    var placed = {};
    items.forEach(function (e) {
      var id = entryId(e);
      var key = JSON.stringify(e);
      var cached = state.chatNodes[id];
      var node;
      if (cached && cached.key === key) {
        node = cached.node;
      } else {
        node = buildEntry(e);
        if (cached) {
          if (cached.node.open) { node.open = true; }
          el.chatList.replaceChild(node, cached.node);
          if (prev === cached.node) { prev = node; }
        }
        state.chatNodes[id] = { node: node, key: key };
        grew = true;
      }
      if (placed[id]) { return; }
      placed[id] = true;
      var next = prev ? prev.nextSibling : el.chatList.firstChild;
      if (node !== next) { el.chatList.insertBefore(node, next); }
      prev = node;
    });
    Object.keys(state.toolNodes).forEach(function (id) {
      if (!seenTools[id]) { delete state.toolNodes[id]; }
    });
    // `running` means the agent process is alive between turns; a turn in
    // progress is `in_flight` (or `thinking` while it reasons).
    var wasRunning = state.chatRunning && state.runningTarget === (state.selected && state.selected.surface_id);
    state.chatRunning = !!(data && (data.in_flight || data.thinking));
    state.runningTarget = state.selected && state.selected.surface_id;
    if (wasRunning && !state.chatRunning) { noticeTurnDone(); }
    el.chatState.classList.toggle('is-working', state.chatRunning);
    el.interrupt.hidden = !state.chatRunning || isPaneReadOnly(state.selected);
    var alive = !!(data && data.running);
    var where = state.selected && state.selected.cwd ? ' · ' + compactPath(state.selected.cwd) : '';
    el.chatState.textContent = (state.chatRunning
      ? tr(data.thinking ? 'Thinking…' : 'Working…') + (data.summary ? ' · ' + data.summary : '')
      : tr(alive ? 'Idle' : 'Stopped') + (data && data.summary ? ' · ' + data.summary : '')) + where;
    if (stick) { el.chatList.scrollTop = el.chatList.scrollHeight; }
    else if (grew) { el.chatJump.hidden = false; }
  }

  // A finished turn is easy to miss with the phone face down or another tab
  // open: mark the tab title and buzz once, until the page is looked at.
  function noticeTurnDone() {
    if (!document.hidden) { return; }
    if (document.title.indexOf(DONE_MARK) !== 0) { document.title = DONE_MARK + document.title; }
    if (window.navigator && typeof window.navigator.vibrate === 'function') { window.navigator.vibrate(DONE_BUZZ_MS); }
  }

  function clearTurnDone() {
    if (document.title.indexOf(DONE_MARK) === 0) { document.title = document.title.slice(DONE_MARK.length); }
  }

  function refreshChat() {
    var t = state.selected;
    if (!t || !t.chat_capable) { return Promise.resolve(); }
    var held = state.chatHeld && state.chatHeld.surface === t.surface_id ? state.chatHeld : null;
    return api('GET', '/api/targets/' + encodeURIComponent(t.surface_id) + '/transcript?limit=200'
      + (held ? '&have=' + encodeURIComponent(held.revision) : ''))
      .then(function (data) {
        if (!isCurrentTarget(t)) { return; }
        // The daemon leaves out the entries that this page named as held.
        if (data && data.unchanged) { data.entries = held.entries; }
        state.chatHeld = data && data.revision
          ? { surface: t.surface_id, revision: data.revision, entries: data.entries } : null;
        renderChat(data);
        state.lastError = null;
        if (t.kind === 'pane' && state.chatRunning && !isPaneReadOnly(t)) { refreshPrompt(t); }
        else { hidePrompt(); }
        if (isChat(t)) {
          var access = tr(isPaneReadOnly(t) ? 'chat transcript · read only' : 'chat');
          setStatus(access + ' · ' + (t.agent_name || t.agent_cli || 'agent') + ' · ' + new Date().toLocaleTimeString());
        }
      })
      .catch(function (err) {
        if (!isCurrentTarget(t)) { return; }
        state.lastError = err;
        if (err.code === 'session_unavailable' && t.kind === 'pane') {
          // A CLI writes its session file only once the first turn starts,
          // so a fresh session has nothing to show yet; that is not an error.
          el.chatList.classList.toggle('empty', true);
          el.chatList.setAttribute('data-empty', tr('New session. Send the first message and the conversation appears here.'));
          setStatus(tr('New session · waiting for the first message'));
          // Until the session file is found nothing says a turn is running,
          // yet the first one can stream or stop on an approval: the screen
          // is the only source, so keep reading it.
          if (!isPaneReadOnly(t)) { refreshPrompt(t); }
          return;
        }
        if (isChat(t)) { setStatus(describeError(err), true); }
        if (err.code === 'not_exposed' || err.code === 'target_gone') {
          return loadTargets();
        }
      });
  }

  // ── approval prompts ─────────────────────────────────────────────────
  //
  // A CLI asking "run this command?" shows the question only on the terminal
  // screen; Chat would just read "working…" forever. While a turn runs the
  // daemon reads the screen and the question is answered here.

  function hidePrompt() {
    el.promptCard.hidden = true;
    el.chatLive.hidden = true;
    state.promptFingerprint = null;
    el.questionCard.hidden = true; state.question = null;
  }

  function refreshQuestion(t) {
    if (!t) { return Promise.resolve(); }
    return api('GET', '/api/targets/' + encodeURIComponent(t.surface_id) + '/questions').then(function (data) {
      var q = data && data.question;
      if (!q || !isCurrentTarget(t)) { el.questionCard.hidden = true; return; }
      if (state.question && state.question.fingerprint === q.fingerprint) { return; }
      state.question = q;
      state.questionAnswers = {};
      el.questionTitle.textContent = q.questions.map(function (item) { return item.question; }).join('\n');
      el.questionOptions.textContent = '';
      q.questions.forEach(function (item, qi) {
        item.options.forEach(function (option, oi) {
          var label = document.createElement('label');
          var input = document.createElement('input');
          input.type = item.multi_select ? 'checkbox' : 'radio';
          input.name = 'question-' + qi;
          input.value = String(oi + 1);
          input.addEventListener('change', function () {
            state.questionAnswers[qi] = Array.prototype.map.call(
              el.questionOptions.querySelectorAll('input[name=\"question-' + qi + '\"]:checked'),
              function (node) { return Number(node.value); }
            );
          });
          label.appendChild(input);
          label.appendChild(document.createTextNode(' ' + option.label));
          el.questionOptions.appendChild(label);
        });
        var other = document.createElement('textarea');
        other.rows = 2;
        other.placeholder = tr('Other answer');
        other.setAttribute('data-question-other', String(qi));
        el.questionOptions.appendChild(other);
      });
      el.questionStatus.textContent = '';
      el.questionCard.hidden = false;
    }).catch(function(){el.questionCard.hidden=true;});
  }
  function answerQuestion() {
    var t = state.selected, q = state.question;
    if (!t || !q) { return; }
    var answers = q.questions.map(function (_, i) {
      return {question_index: i, selected: state.questionAnswers[i] || []};
    });
    q.questions.forEach(function (item, i) {
      var otherInput = el.questionOptions.querySelectorAll('textarea[data-question-other="' + i + '"]')[0];
      var otherText = otherInput ? otherInput.value.trim() : '';
      if (!otherText) { return; }
      var otherIndex = item.options.length + 1;
      if (item.multi_select) {
        if (answers[i].selected.indexOf(otherIndex) < 0) { answers[i].selected.push(otherIndex); }
      } else {
        answers[i].selected = [otherIndex];
      }
      answers[i].other = otherText;
    });
    if (answers.some(function (answer) { return !answer.selected.length; })) {
      el.questionStatus.textContent = tr('Choose an answer for each question.');
      return;
    }
    el.questionSubmit.disabled = true;
    api('POST', '/api/targets/' + encodeURIComponent(t.surface_id) + '/questions/' + encodeURIComponent(q.id) + '/answer', {
      fingerprint: q.fingerprint,
      answers: answers
    }).then(hidePrompt).catch(function (err) {
      el.questionStatus.textContent = err.code === 'prompt_gone' ? tr('The question has expired.') : describeError(err);
    }).then(function () {
      el.questionSubmit.disabled = false;
    });
  }

  function showPreview(lines) {
    var text = (lines || []).join('\n');
    el.chatLive.textContent = text;
    el.chatLive.hidden = !text;
  }

  function refreshPrompt(t) {
    if (state.promptAnswering) { return; }
    api('GET', '/api/targets/' + encodeURIComponent(t.surface_id) + '/prompt')
      .then(function (data) {
        if (!isCurrentTarget(t) || state.promptAnswering) { return; }
        var prompt = data && data.prompt;
        if (!prompt) {
          el.promptCard.hidden = true;
          state.promptFingerprint = null;
          showPreview(data && data.preview);
          return;
        }
        el.chatLive.hidden = true;
        if (prompt.fingerprint === state.promptFingerprint) { return; }
        state.promptFingerprint = prompt.fingerprint;
        el.promptQuestion.textContent = prompt.question;
        showPromptContext(prompt.context || [], false);
        el.promptStatus.textContent = '';
        el.promptOptions.textContent = '';
        prompt.options.forEach(function (option) {
          var button = document.createElement('button');
          button.type = 'button';
          button.textContent = option.index + '. ' + option.label;
          button.addEventListener('click', function () { answerPrompt(t, prompt.fingerprint, option.index); });
          el.promptOptions.appendChild(button);
        });
        el.promptCard.hidden = false;
      })
      .catch(function () { hidePrompt(); });
  }

  // The CLI's dialog carries tips and wrapped fragments above the command;
  // the last lines (what it does, then the command itself) are what decides
  // the answer, and the rest is a tap away.
  function showPromptContext(lines, expanded) {
    var shown = expanded ? lines : lines.slice(-PROMPT_CONTEXT_SHOWN);
    el.promptContext.textContent = (!expanded && lines.length > shown.length ? '… ' : '') + shown.join('\n');
    state.promptContextLines = lines;
    state.promptContextExpanded = expanded;
  }

  function answerPrompt(t, fingerprint, index) {
    state.promptAnswering = true;
    Array.prototype.forEach.call(el.promptOptions.children, function (button) { button.disabled = true; });
    el.promptStatus.classList.toggle('error', false);
    el.promptStatus.textContent = tr('Sending…');
    api('POST', '/api/targets/' + encodeURIComponent(t.surface_id) + '/prompt', { fingerprint: fingerprint, index: index })
      .then(function () {
        state.promptAnswering = false;
        hidePrompt();
        refreshChat();
      })
      .catch(function (err) {
        state.promptAnswering = false;
        if (err.code === 'prompt_gone') { hidePrompt(); refreshChat(); return; }
        Array.prototype.forEach.call(el.promptOptions.children, function (button) { button.disabled = false; });
        el.promptStatus.classList.toggle('error', true);
        el.promptStatus.textContent = describeError(err);
      });
  }

  function refreshScreen() {
    var t = state.selected;
    if (!t || isChat(t)) { return Promise.resolve(); }
    var stickToBottom = isAtBottom(el.screen);
    return api('GET', '/api/targets/' + encodeURIComponent(t.surface_id) + '/screen?lines=' + SCREEN_LINES + '&format=styled')
      .then(function (data) {
        if (!isCurrentTarget(t)) { return; }
        var styled = data && Array.isArray(data.rows);
        // Compare the serialized frame so an unchanged screen is not redrawn.
        var key = styled ? JSON.stringify([data.columns, data.rows, data.cursor]) : ((data && data.text) || '');
        if (key !== state.lastText) {
          state.lastText = key;
          if (styled) {
            renderStyled(data.rows, data.cursor || null, data.columns);
          } else {
            resetScreen();
            el.screen.textContent = (data && data.text) || '';
          }
          if (stickToBottom) {
            el.screen.scrollTop = el.screen.scrollHeight;
          }
        }
        el.jump.hidden = isAtBottom(el.screen);
        state.lastError = null;
        var when = new Date().toLocaleTimeString();
        if (!isChat(t)) {
          setStatus((t.kind === 'leader' ? tr('leader') : (t.agent_cli || 'pane')) + ' · ' + when);
        }
      })
      .catch(function (err) {
        if (!isCurrentTarget(t)) { return; }
        state.lastError = err;
        if (!isChat(t)) { setStatus(describeError(err), true); }
        if (err.code === 'not_exposed' || err.code === 'target_gone') {
          return loadTargets();
        }
      });
  }

  function formatAge(iso) {
    var ms = Date.now() - Date.parse(iso || '');
    if (!isFinite(ms) || ms < 0) { return ''; }
    var min = Math.floor(ms / 60000);
    if (min < 1) { return tr('just now'); }
    if (min < 60) { return tr('{n} min ago', { n: min }); }
    var hours = Math.floor(min / 60);
    return hours < 24 ? tr('{n} h ago', { n: hours }) : tr('{n} d ago', { n: Math.floor(hours / 24) });
  }

  function refreshRequests() {
    var t = state.selected;
    if (!t || t.kind !== 'leader') { return Promise.resolve(); }
    return api('GET', '/api/targets/' + encodeURIComponent(t.surface_id) + '/requests')
      .then(function (data) {
        var items = (data && data.requests) || [];
        el.requestsCount.textContent = String(items.length);
        el.requestsList.textContent = '';
        items.slice(-8).reverse().forEach(function (r) {
          var li = document.createElement('li');
          var main = document.createElement('div');
          main.className = 'req-main';
          var preview = document.createElement('span');
          preview.className = 'req-preview';
          preview.textContent = r.preview || String(r.id || r.request_id || '?').slice(0, 8);
          var meta = document.createElement('span');
          meta.className = 'muted req-meta';
          var bits = [formatAge(r.created_at), String(r.id || r.request_id || '').slice(0, 8)];
          if (r.status === 'queued' && r.wake_attempts >= 1) { bits.push(tr('woken {n}×', { n: r.wake_attempts })); }
          meta.textContent = bits.filter(Boolean).join(' · ');
          main.appendChild(preview);
          main.appendChild(meta);
          var st = document.createElement('span');
          st.className = 'req-status req-' + (r.status || 'queued');
          st.textContent = r.status || '';
          li.appendChild(main);
          li.appendChild(st);
          el.requestsList.appendChild(li);
        });
      })
      .catch(function () { /* the screen poll already reports errors */ });
  }

  function refreshNow() {
    if (state.inFlight) { return; }
    state.inFlight = true;
    el.refresh.disabled = true;
    loadTargets().then(function () {
      return Promise.all([refreshScreen(), refreshChat(), refreshRequests()]).then(function () { return refreshQuestion(state.selected); });
    }).catch(function (err) {
      setStatus(describeError(err), true);
    }).then(done, done);
    function done() {
      state.inFlight = false;
      el.refresh.disabled = false;
    }
  }

  function startPolling() {
    stopPolling();
    state.pollTimer = window.setInterval(function () {
      // Hidden pages stop polling, except for the transcript of a running
      // turn: that is how a turn ending in a background tab gets noticed.
      if (document.hidden) {
        if (state.chatRunning && isChat(state.selected)) { refreshChat(); }
        return;
      }
      refreshNow();
    }, POLL_MS);
    // A running agent turn streams text; poll it twice as often.
    state.fastPollTimer = window.setInterval(function () {
      if (document.hidden || !state.chatRunning || !isChat(state.selected)) { return; }
      refreshNow();
    }, POLL_MS / 2);
  }

  function stopPolling() {
    if (state.pollTimer) {
      window.clearInterval(state.pollTimer);
      state.pollTimer = null;
    }
    if (state.fastPollTimer) {
      window.clearInterval(state.fastPollTimer);
      state.fastPollTimer = null;
    }
  }

  // ── input ────────────────────────────────────────────────────────────

  function closeCommandPicker(focusInput) {
    el.commandPicker.hidden = true;
    el.commandsToggle.setAttribute('aria-expanded', 'false');
    el.commandSearch.setAttribute('aria-expanded', 'false');
    el.text.setAttribute('aria-expanded', 'false');
    el.text.removeAttribute('aria-activedescendant');
    el.commandSearch.removeAttribute('aria-activedescendant');
    state.commandGeneration++;
    if (focusInput) { el.text.focus(); }
  }

  function openCommandPicker(query, focusSearch) {
    if (el.commandsToggle.hidden) { return; }
    if (!el.modelPicker.hidden) { closeModelPicker(); }
    var wasClosed = el.commandPicker.hidden;
    el.commandPicker.hidden = false;
    el.commandsToggle.setAttribute('aria-expanded', 'true');
    el.commandSearch.setAttribute('aria-expanded', 'true');
    el.text.setAttribute('aria-expanded', 'true');
    el.commandSearch.value = query || '';
    state.commandSelection = 0;
    if (wasClosed) {
      state.commandFilter = query && query.charAt(0) === '$' ? 'skill' : 'all';
      loadCommandCatalog();
    } else {
      renderCommands();
    }
    if (focusSearch) { el.commandSearch.focus(); }
  }

  function loadCommandCatalog() {
    var t = state.selected;
    var generation = ++state.commandGeneration;
    state.commandLoading = true;
    state.commandError = null;
    state.commandWarning = '';
    state.commandItems = [];
    renderCommands();
    api('GET', '/api/targets/' + encodeURIComponent(t.surface_id) + '/commands')
      .then(function (data) {
        if (generation !== state.commandGeneration || el.commandPicker.hidden) { return; }
        // Translated before search, so a Korean query matches built-in help.
        state.commandItems = (data && Array.isArray(data.items) ? data.items : []).map(function (item) {
          if (!item) { return item; }
          var copy = Object.assign({}, item, { reason: trServer(item.reason) });
          if (item.source === 'builtin') { copy.description = trServer(item.description); }
          return copy;
        });
        state.commandWarning = data && data.warning ? trServer(data.warning) : '';
      })
      .catch(function (err) {
        if (generation !== state.commandGeneration) { return; }
        state.commandError = err;
      })
      .then(function () {
        if (generation !== state.commandGeneration) { return; }
        state.commandLoading = false;
        renderCommands();
      });
  }

  var COMMAND_RANK_NONE = 3;

  // A name hit must outrank a description hit: "/model" would otherwise list
  // /cso first because its description mentions "threat model".
  function commandMatchRank(item, query) {
    var name = String(item.name || '').toLowerCase();
    if (name === query) { return 0; }
    if (name.indexOf(query) === 0) { return 1; }
    if (name.indexOf(query) !== -1 || String(item.invocation || '').toLowerCase().indexOf(query) !== -1) { return 2; }
    return String(item.description || '').toLowerCase().indexOf(query) !== -1 ? COMMAND_RANK_NONE - 0.5 : COMMAND_RANK_NONE;
  }

  function renderCommands() {
    var query = el.commandSearch.value.trim().replace(/^[/$]/, '').toLowerCase();
    state.commandRows = state.commandItems.filter(function (item) {
      if (state.commandFilter !== 'all' && item.kind !== state.commandFilter) { return false; }
      return !query || commandMatchRank(item, query) < COMMAND_RANK_NONE;
    });
    if (query) {
      // Array.prototype.sort is stable, so ties keep the daemon's alphabetical order.
      state.commandRows.sort(function (a, b) { return commandMatchRank(a, query) - commandMatchRank(b, query); });
    }
    if (!state.commandRows[state.commandSelection] || state.commandRows[state.commandSelection].selectable === false) {
      state.commandSelection = -1;
      state.commandRows.some(function (item, index) {
        if (item.selectable === false) { return false; }
        state.commandSelection = index;
        return true;
      });
    }
    el.commandFilterAll.setAttribute('aria-pressed', String(state.commandFilter === 'all'));
    el.commandFilterCommands.setAttribute('aria-pressed', String(state.commandFilter === 'command'));
    el.commandFilterSkills.setAttribute('aria-pressed', String(state.commandFilter === 'skill'));
    el.commandList.textContent = '';
    el.commandList.setAttribute('aria-busy', String(state.commandLoading));
    el.commandStatus.classList.toggle('error', !!state.commandError);
    el.commandStatus.textContent = state.commandLoading ? tr('Loading the list…')
      : state.commandError ? tr("Couldn't load the list. {error}", { error: describeError(state.commandError) })
      : state.commandRows.length ? state.commandWarning
      : tr(query ? 'No results.' : 'No commands or skills to show.');
    if (state.commandError) {
      var retry = document.createElement('button');
      retry.type = 'button';
      retry.textContent = tr('Retry');
      retry.addEventListener('click', loadCommandCatalog);
      el.commandStatus.appendChild(retry);
    }
    state.commandRows.forEach(function (item, index) {
      var row = document.createElement('button');
      row.type = 'button';
      row.className = 'command-option';
      row.id = 'command-option-' + index;
      row.setAttribute('role', 'option');
      row.tabIndex = -1;
      row.setAttribute('aria-selected', String(index === state.commandSelection));
      row.setAttribute('aria-disabled', String(item.selectable === false));
      row.disabled = item.selectable === false;
      var name = document.createElement('span');
      name.className = 'command-name';
      name.textContent = item.invocation + (item.argument_hint ? ' ' + item.argument_hint : '');
      var kind = document.createElement('span');
      kind.className = 'command-kind';
      kind.textContent = tr(item.kind === 'skill' ? 'Skill' : 'Command');
      var description = document.createElement('span');
      description.className = 'command-description';
      var scope = {builtin:'Built-in', project:'Project', user:'User', plugin:'Plugin'}[item.source];
      scope = scope ? tr(scope) : '';
      description.textContent = (item.reason || item.description || '') + (scope ? ' · ' + scope : '');
      row.appendChild(name);
      row.appendChild(kind);
      row.appendChild(description);
      row.addEventListener('mousedown', function (ev) { ev.preventDefault(); });
      row.addEventListener('click', function () { chooseCommand(index); });
      el.commandList.appendChild(row);
    });
    if (state.commandSelection >= 0) {
      var active = 'command-option-' + state.commandSelection;
      el.commandSearch.setAttribute('aria-activedescendant', active);
      el.text.setAttribute('aria-activedescendant', active);
    } else {
      el.commandSearch.removeAttribute('aria-activedescendant');
      el.text.removeAttribute('aria-activedescendant');
    }
  }

  function chooseCommand(index) {
    var item = state.commandRows[index];
    if (!item || item.selectable === false) { return; }
    if (item.action === 'pick_model' || item.action === 'pick_effort') {
      closeCommandPicker(false);
      openModelPicker(item.action === 'pick_effort' ? 'effort' : 'model');
      return;
    }
    // Menus and screen output never reach Chat: once this command is sent,
    // the terminal view is where its answer is.
    state.terminalAfterSend = item.action === 'terminal' ? item.invocation : null;
    var draft = el.text.value;
    var argumentsText = /^[/$]/.test(draft) ? draft.replace(/^[/$]\S*\s*/, '') : draft;
    el.text.value = item.invocation + ' ' + argumentsText;
    saveUnsent();
    closeCommandPicker(true);
    fitTextarea();
    el.text.setSelectionRange(el.text.value.length, el.text.value.length);
  }

  // ── model picker ─────────────────────────────────────────────────────
  //
  // `/model` opens a menu inside the terminal that Chat cannot show, so the
  // daemon drives that menu key by key (it takes seconds) and the page only
  // picks a row.

  function closeModelPicker() {
    el.modelPicker.hidden = true;
    state.modelGeneration = (state.modelGeneration || 0) + 1;
  }

  function setModelStatus(text, isError) {
    el.modelStatus.textContent = text;
    el.modelStatus.classList.toggle('error', !!isError);
  }

  // The model and effort sheets share one picker: only where the rows come
  // from and where a pick is posted differ.
  var PICKERS = {
    model: {
      title: tr('Choose a model'),
      path: '/models',
      rows: function (data) { return data; },
      post: function (id, custom) { return ['/model', custom ? { model: id, custom: true } : { model: id }]; },
    },
    effort: {
      title: tr('Reasoning effort'),
      path: '/effort',
      rows: function (data) {
        return {
          current_model: data.current,
          custom: false,
          models: (data.levels || []).map(function (level) {
            return { id: level, label: level, description: '', current: level === data.current };
          }),
        };
      },
      post: function (id) { return ['/effort', { level: id }]; },
    },
  };

  function openModelPicker(kind) {
    var t = state.selected;
    if (!t) { return; }
    var picker = PICKERS[kind || 'model'];
    state.pickerKind = kind || 'model';
    var generation = (state.modelGeneration || 0) + 1;
    state.modelGeneration = generation;
    el.modelPicker.hidden = false;
    el.modelTitle.textContent = picker.title;
    el.modelList.textContent = '';
    el.modelCustom.hidden = true;
    setModelStatus(tr('Reading the terminal menu…'));
    api('GET', '/api/targets/' + encodeURIComponent(t.surface_id) + picker.path, undefined, MENU_READ_TIMEOUT_MS)
      .then(function (raw) {
        if (generation !== state.modelGeneration) { return; }
        var data = picker.rows(raw);
        setModelStatus(data.current_model ? tr('Current: {model}', { model: data.current_model }) : '');
        el.modelCustom.hidden = !data.custom;
        (data.models || []).forEach(function (model) {
          var row = document.createElement('button');
          row.type = 'button';
          row.className = 'command-option';
          row.setAttribute('role', 'option');
          row.setAttribute('aria-selected', String(!!model.current));
          var name = document.createElement('span');
          name.className = 'command-name';
          name.textContent = model.label;
          var tag = document.createElement('span');
          tag.className = 'command-kind';
          tag.textContent = model.current ? tr('Current') : '';
          var description = document.createElement('span');
          description.className = 'command-description';
          description.textContent = model.description || '';
          row.appendChild(name);
          row.appendChild(tag);
          row.appendChild(description);
          row.addEventListener('click', function () { applyModel(model.id); });
          el.modelList.appendChild(row);
        });
      })
      .catch(function (err) {
        if (generation !== state.modelGeneration) { return; }
        setModelStatus(tr("Couldn't load the list. {error}", { error: describeError(err) }), true);
      });
  }

  function applyModel(id, custom) {
    var t = state.selected;
    if (!t || !id) { return; }
    var generation = state.modelGeneration;
    setModelPickerBusy(true);
    setModelStatus(tr(custom ? 'Changing…' : 'Changing it from the terminal menu…'));
    var request = PICKERS[state.pickerKind || 'model'].post(id, custom);
    api('POST', '/api/targets/' + encodeURIComponent(t.surface_id) + request[0], request[1])
      .then(function (data) {
        setModelPickerBusy(false);
        if (generation !== state.modelGeneration) { return; }
        closeModelPicker();
        var note = data.message || tr('{command} {id} sent', { command: request[0], id: id });
        note += ' · ' + tr(data.session_only ? 'this session only' : 'saved as default');
        setSendStatus(note);
        if (isChat(t) || isAgent(t)) { refreshChat(); }
      })
      .catch(function (err) {
        setModelPickerBusy(false);
        if (generation !== state.modelGeneration) { return; }
        setModelStatus(tr("Couldn't change it. {error}", { error: describeError(err) }), true);
      });
  }

  // A second tap while Codex's menu is being driven would only come back
  // `model_change_in_flight` and overwrite the progress line.
  function setModelPickerBusy(busy) {
    Array.prototype.forEach.call(el.modelList.children, function (row) { row.disabled = busy; });
    Array.prototype.forEach.call(el.modelCustom.querySelectorAll('button, input'), function (node) { node.disabled = busy; });
  }

  function commandKeydown(ev) {
    if (el.commandPicker.hidden || ev.isComposing) { return false; }
    if (ev.key === 'Escape') {
      ev.preventDefault();
      closeCommandPicker(true);
      return true;
    }
    if (ev.key === 'ArrowDown' || ev.key === 'ArrowUp') {
      ev.preventDefault();
      if (state.commandRows.length) {
        var step = ev.key === 'ArrowDown' ? 1 : -1;
        for (var attempt = 0; attempt < state.commandRows.length; attempt++) {
          state.commandSelection = (state.commandSelection + step + state.commandRows.length) % state.commandRows.length;
          if (state.commandRows[state.commandSelection].selectable !== false) { break; }
        }
        renderCommands();
        var row = el.commandList.children[state.commandSelection];
        if (row) { row.scrollIntoView({block:'nearest'}); }
      }
      return true;
    }
    if ((ev.key === 'Enter' && !ev.metaKey && !ev.ctrlKey) || ev.key === 'Tab') {
      if (state.commandRows.length) {
        ev.preventDefault();
        chooseCommand(state.commandSelection);
        return true;
      }
    }
    return false;
  }

  function sendText(text) {
    var t = state.selected;
    if (!t || isPaneReadOnly(t) || state.sendInFlight) { return; }
    var command = text.trim();
    if (t.kind === 'pane' && isChat(t) && (t.agent_cli === 'claude' || t.agent_cli === 'codex')) {
      if (command === '/model' || (command === '/effort' && t.agent_cli === 'claude')) {
        openModelPicker(command === '/effort' ? 'effort' : 'model');
        return;
      }
      state.commandItems.forEach(function (item) {
        if (item.action === 'terminal' && item.invocation === command) { state.terminalAfterSend = command; }
      });
    }
    var chatInput = isAgent(t) || isChat(t);
    var pending = state.pendingSends.filter(function (item) { return item.target === t.surface_id; })[0];
    if (!pending || pending.text !== text || pending.chat !== chatInput) {
      pending = { target: t.surface_id, text: text, chat: chatInput, id: requestId() };
      state.pendingSends = state.pendingSends
        .filter(function (item) { return item.target !== t.surface_id; })
        .concat(pending).slice(-PENDING_SEND_LIMIT);
    }
    saveUnsent();
    var id = pending.id;
    var terminalCommand = state.terminalAfterSend;
    state.sendInFlight = true;
    el.send.disabled = true;
    setSendStatus(tr('sending…'));
    var body = { text: text, request_id: id, mode: chatInput ? 'chat' : 'terminal' };
    // Send means Enter in a terminal: the daemon delivers text and Return as
    // one turn so a separate Enter cannot race the paste.
    if (!chatInput && t.kind === 'pane') { body.submit = true; }
    var sendPath = isAgent(t) ? '/mesh-send' : '/text';
    api('POST', '/api/targets/' + encodeURIComponent(t.surface_id) + sendPath, body, SEND_TIMEOUT_MS)
      .then(function (data) {
        if (!data || data.state === 'failed') {
          var failure = data && data.error;
          var error = new Error(failure && trServer(failure.message) || 'text submission failed');
          if (failure) { error.code = failure.code; }
          throw error;
        }
        state.pendingSends = state.pendingSends.filter(function (item) { return item !== pending; });
        state.terminalAfterSend = null;
        if (!isCurrentTarget(t)) {
          if (state.drafts[t.surface_id] === text) { delete state.drafts[t.surface_id]; }
          return;
        }
        if (el.text.value === text) {
          el.text.value = '';
          fitTextarea();
        }
        if (t.kind === 'leader') {
          var bits = ['queued ' + String(data.request_id || id).slice(0, 8)];
          if (data.wake_dispatched) { bits.push('leader woken'); }
          if (data.request_replayed) { bits.push('replayed'); }
          setSendStatus(bits.join(' · '));
        } else {
          // Older servers set delivered on every successful Chat request.
          var receipt = data.state || 'submitted';
          setSendStatus((data.deduplicated ? 'already ' : '') +
            (receipt === 'delivered' ? 'delivered' : 'submitted'));
        }
        var opensTerminal = terminalCommand && chatInput && text.indexOf(terminalCommand) === 0;
        if (opensTerminal) {
          setMode('terminal');
        }
        refreshNow();
      })
      .catch(function (err) {
        setSendStatus(describeError(err), true);
      })
      .then(function () {
        state.sendInFlight = false;
        el.send.disabled = false;
        saveUnsent();
      });
  }

  function sendKey(key) {
    var t = state.selected;
    if (!t) { return Promise.resolve(); }
    setSendStatus(tr('key {key}…', { key: key }));
    return api('POST', '/api/targets/' + encodeURIComponent(t.surface_id) + '/key', { key: key })
      .then(function () {
        setSendStatus(tr('sent {key}', { key: key }));
        window.setTimeout(refreshNow, 250);
      })
      .catch(function (err) {
        setSendStatus(describeError(err), true);
      });
  }

  // ── wiring ───────────────────────────────────────────────────────────

  el.back.addEventListener('click', leaveTarget);
  if (window.addEventListener) { window.addEventListener('popstate', route); }
  el.pickerSearch.addEventListener('input', renderPicker);
  var savedSort = readStore('term-mesh-sort', 'workspace');
  if (Object.prototype.hasOwnProperty.call(PICKER_SORTS, savedSort)) { state.pickerSort = savedSort; }
  el.pickerSort.value = state.pickerSort;
  el.pickerSort.addEventListener('change', function () {
    state.pickerSort = el.pickerSort.value;
    renderPicker();
    el.pickerList.scrollTop = 0;
    // Last: a browser that refuses to store throws here.
    window.localStorage.setItem('term-mesh-sort', JSON.stringify(state.pickerSort));
  });
  [[el.pickerAll, 'all'], [el.pickerAgents, 'agents'], [el.pickerShells, 'shells']].forEach(function (filter) {
    filter[0].addEventListener('click', function () {
      state.pickerFilter = filter[1];
      renderPicker();
      el.pickerList.scrollTop = 0;
    });
  });

  el.refresh.addEventListener('click', function () {
    refreshNow();
  });

  el.viewChat.addEventListener('click', function () { setMode('chat'); });
  el.viewTerminal.addEventListener('click', function () { setMode('terminal'); });

  el.screen.addEventListener('scroll', function () {
    el.jump.hidden = isAtBottom(el.screen);
  });

  el.promptContext.addEventListener('click', function () {
    showPromptContext(state.promptContextLines || [], !state.promptContextExpanded);
  });
  el.questionSubmit.addEventListener('click', answerQuestion);

  el.chatList.addEventListener('scroll', function () {
    if (isAtBottom(el.chatList)) { el.chatJump.hidden = true; }
  });

  el.chatJump.addEventListener('click', function () {
    el.chatList.scrollTop = el.chatList.scrollHeight;
    el.chatJump.hidden = true;
  });

  el.jump.addEventListener('click', function () {
    el.screen.scrollTop = el.screen.scrollHeight;
    el.jump.hidden = true;
  });

  el.interrupt.addEventListener('click', function () {
    var t = state.selected;
    if (!isChat(t) || isPaneReadOnly(t)) { return; }
    el.interrupt.disabled = true;
    api('POST', '/api/targets/' + encodeURIComponent(t.surface_id) + '/interrupt', {})
      .then(function () { setSendStatus(tr('interrupted')); refreshNow(); })
      .catch(function (err) { setSendStatus(describeError(err), true); })
      .then(function () { el.interrupt.disabled = false; });
  });

  el.keys.addEventListener('click', function (ev) {
    var btn = ev.target.closest('button[data-key]');
    if (!btn) { return; }
    sendKey(btn.getAttribute('data-key'));
  });

  el.keysToggle.addEventListener('click', function () {
    var stick = isAtBottom(el.screen);
    state.keysOpen = !state.keysOpen;
    el.keysToggle.setAttribute('aria-expanded', String(state.keysOpen));
    el.keys.hidden = !state.keysOpen;
    if (stick) { el.screen.scrollTop = el.screen.scrollHeight; }
  });

  el.commandsToggle.addEventListener('click', function () {
    if (el.commandPicker.hidden) { openCommandPicker('', true); }
    else { closeCommandPicker(true); }
  });
  el.commandClose.addEventListener('click', function () { closeCommandPicker(true); });
  el.modelClose.addEventListener('click', function () { closeModelPicker(); el.text.focus(); });
  el.modelCustom.addEventListener('submit', function (ev) {
    ev.preventDefault();
    applyModel(el.modelCustomId.value.trim(), true);
  });
  el.commandSearch.addEventListener('input', function () { state.commandSelection = 0; renderCommands(); });
  el.commandSearch.addEventListener('keydown', commandKeydown);
  [[el.commandFilterAll, 'all'], [el.commandFilterCommands, 'command'], [el.commandFilterSkills, 'skill']].forEach(function (filter) {
    filter[0].addEventListener('click', function () {
      state.commandFilter = filter[1];
      state.commandSelection = 0;
      renderCommands();
    });
  });
  el.text.addEventListener('input', function (ev) {
    fitTextarea();
    saveUnsent();
    if (ev.isComposing) { return; }
    if (/^[/$]\S*$/.test(el.text.value)) { openCommandPicker(el.text.value, false); }
    else { closeCommandPicker(false); }
  });

  el.form.addEventListener('submit', function (ev) {
    ev.preventDefault();
    if (state.sendInFlight) { return; }
    closeCommandPicker(false);
    var text = el.text.value;
    if (text.trim()) {
      sendText(text);
      return;
    }
    // An empty send is a bare Enter, only where Enter means something.
    var t = state.selected;
    if (!t || t.kind !== 'pane' || isChat(t) || isPaneReadOnly(t)) { return; }
    el.send.disabled = true;
    sendKey('Enter').then(function () { el.send.disabled = false; });
  });

  el.text.addEventListener('keydown', function (ev) {
    if (commandKeydown(ev)) { return; }
    // Cmd/Ctrl+Enter sends; plain Enter inserts a newline on phones.
    if (ev.key === 'Enter' && (ev.metaKey || ev.ctrlKey)) {
      ev.preventDefault();
      el.form.requestSubmit ? el.form.requestSubmit() : el.form.dispatchEvent(new Event('submit'));
    }
  });

  document.addEventListener('visibilitychange', function () {
    if (!document.hidden) { clearTurnDone(); refreshNow(); }
  });

  // Which app this page belongs to: a tagged Debug app serves the same page
  // on another port, and without this a viewer cannot tell them apart.
  localizePage();
  restoreUnsent();
  followKeyboard();

  api('GET', '/api/health')
    .then(function (health) {
      var where = window.location.host;
      if (health && health.tag) {
        el.buildTag.textContent = 'DEV ' + health.tag;
        el.buildTag.hidden = false;
        document.title = 'term-mesh DEV ' + health.tag;
      }
      el.emptyApp.textContent = tr("{app} · {host} · Only this app's panes appear here.", {
        app: health && health.tag ? 'term-mesh DEV ' + health.tag : 'term-mesh',
        host: where
      });
    })
    .catch(function () {});

  state.openId = surfaceFromPath();
  el.sessionTitle.hidden = true;
  loadTargets()
    .then(function () { refreshNow(); startPolling(); })
    .catch(function (err) {
      setStatus(describeError(err), true);
      startPolling();
    });
})();
