const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');
const vm = require('node:vm');

const source = fs.readFileSync(path.join(__dirname, '../Resources/mobile/app.js'), 'utf8');

function element() {
  const listeners = new Map();
  const classes = new Set();
  let content = '';
  return {
    get textContent() { return content; },
    set textContent(value) { content = value; this.children = []; },
    get childNodes() { return this.children; },
    get firstChild() { return this.children[0] ?? null; },
    get nextSibling() {
      const siblings = this.parentNode?.children ?? [];
      return siblings[siblings.indexOf(this) + 1] ?? null;
    },
    hidden: false, disabled: false, value: '', children: [],
    scrollHeight: 0, scrollTop: 0, clientHeight: 0,
    style: { removeProperty() {} },
    classList: {
      toggle(name, enabled) { if (enabled) classes.add(name); else classes.delete(name); },
      contains(name) { return classes.has(name); },
    },
    attributes: {},
    setAttribute(name, value) { this.attributes[name] = value; },
    getAttribute(name) { return this.attributes[name] ?? null; },
    addEventListener(name, callback) { listeners.set(name, callback); },
    dispatch(name, event = {}) { listeners.get(name)?.({ preventDefault() {}, ...event }); },
    focus() {}, scrollIntoView() {}, removeAttribute() {},
    setSelectionRange() {},
    querySelectorAll(selector) {
      const match = selector.match(/textarea\[data-question-other="(\d+)"\]/);
      return match ? this.children.filter(child => child.attributes?.['data-question-other'] === match[1]) : [];
    },
    appendChild(child) { this.children.push(child); child.parentNode = this; },
    insertBefore(child, next) {
      child.parentNode?.removeChild(child);
      this.children.splice(next ? this.children.indexOf(next) : this.children.length, 0, child);
      child.parentNode = this;
    },
    removeChild(child) { this.children = this.children.filter(item => item !== child); },
    replaceChild(next, old) { this.children[this.children.indexOf(old)] = next; next.parentNode = this; },
  };
}

// The elements of index.html that carry text or a translatable attribute,
// so the startup lookup has something to translate.
function staticNodes(html) {
  const found = [];
  for (const match of html.matchAll(/<(\w+)((?:\s[^>]*)?)>([^<]*)/g)) {
    const node = element();
    for (const attr of match[2].matchAll(/([\w-]+)(?:="([^"]*)")?/g)) {
      node.attributes[attr[1]] = (attr[2] ?? '').replace(/&amp;/g, '&');
    }
    node.textContent = match[3].replace(/&amp;/g, '&').trim();
    found.push(node);
  }
  return found;
}

function page(initial, saved = {}, health = {}, options = {}) {
  const nodes = new Map();
  const markup = options.html ? staticNodes(options.html) : [];
  for (const node of markup) { if (node.attributes.id) nodes.set(node.attributes.id, node); }
  const intervals = new Map();
  const storage = new Map(Object.entries(saved));
  const session = new Map(options.session);
  const requests = [];
  let targets = initial;
  let pendingTargets = null;
  let pendingText = null;
  let textError = false;
  const timers = new Map();
  let timerId = 0;
  let targetsError = null;
  let pendingTargetsBody = null;
  let transcript = {entries: [], running: true};
  let commandError = false;
  let commandWarning = null;
  let modelError = null;
  let pendingCommands = null;
  let prompt = null;
  let question = null;
  let preview = [];
  let transcriptError = null;
  let pendingModels = null;
  let models = { cli: 'codex', custom: false, current_model: 'Jev Auto', models: [
    { id: 'GLM 5', label: 'GLM 5', description: 'GLM', current: false },
    { id: 'Jev Auto', label: 'Jev Auto', description: 'auto', current: true },
  ] };
  let commands = [
    {name:'help', invocation:'/help', kind:'command', description:'도움말', source:'builtin', selectable:true},
    {name:'rc', invocation:'/rc', kind:'skill', description:'모바일 원격 제어', source:'user', selectable:true},
    {name:'deploy', invocation:'/deploy', kind:'skill', description:'배포 작업', source:'project', selectable:true},
  ];
  const copied = [];
  const documentListeners = new Map();
  const document = {
    hidden: false, title: 'term-mesh', body: element(),
    getElementById(id) {
      if (!nodes.has(id)) nodes.set(id, element());
      return nodes.get(id);
    },
    createElement: element,
    createTextNode(text) { const node = element(); node.textContent = text; return node; },
    addEventListener(name, callback) { documentListeners.set(name, callback); },
    documentElement: { lang: 'en' },
    querySelectorAll(selector) {
      const name = selector.match(/^\[([\w-]+)\]$/)[1];
      return markup.filter(node => name in node.attributes);
    },
  };
  const visited = [options.path ?? '/t/pane-1'];
  const windowListeners = new Map();
  const location = { pathname: visited[0], host: 'mac', hostname: 'mac' };
  const window = {
    location,
    addEventListener(name, callback) { windowListeners.set(name, callback); },
    history: {
      replaceState(_state, _title, url) { visited[visited.length - 1] = url; location.pathname = url; },
      pushState(_state, _title, url) { visited.push(url); location.pathname = url; },
      back() { visited.pop(); location.pathname = visited.at(-1); windowListeners.get('popstate')(); },
    },
    localStorage: { getItem: key => storage.get(key) ?? null, setItem: (key, value) => storage.set(key, value) },
    sessionStorage: { getItem: key => session.get(key) ?? null, setItem: (key, value) => session.set(key, value) },
    visualViewport: options.viewport,
    navigator: { language: options.language ?? 'en-US', userAgent: options.userAgent ?? '', clipboard: { writeText: async text => { copied.push(text); } } },
    setInterval(callback, ms) { intervals.set(ms, callback); return ms; },
    clearInterval(ms) { intervals.delete(ms); },
    AbortController,
    setTimeout(callback, ms) { const id = ++timerId; timers.set(id, {callback, ms}); return id; },
    clearTimeout(id) { timers.delete(id); },
  };
  options.storage?.(window.localStorage);
  options.sessionStorage?.(window);
  const response = body => ({ ok: true, text: async () => JSON.stringify(body) });
  const bodies = [];
  const fetch = async (url, init) => {
    requests.push(url);
    if (init && init.body) bodies.push([url, JSON.parse(init.body)]);
    if (url.split('?')[0] === '/api/targets') {
      if (targetsError) {
        const error = targetsError;
        targetsError = null;
        throw error;
      }
      if (pendingTargets) return pendingTargets;
      if (pendingTargetsBody) return {ok:true, text:() => pendingTargetsBody};
      const surface = new URL(url, 'http://mac').searchParams.get('surface');
      return response({
        targets: targets.filter(t => !surface || t.surface_id === surface),
        attention: targets.filter(t => t.attention).map(t => ({ surface_id: t.surface_id, id: t.attention.id })),
      });
    }
    if (url.endsWith('/commands')) {
      if (commandError) { commandError = false; throw new Error('catalog unavailable'); }
      if (pendingCommands) return pendingCommands;
      return response(commandWarning ? {items:commands, warning:commandWarning} : {items:commands});
    }
    if (url.endsWith('/recipient')) return response({host:'peer owner', agent_name:'worker'});
    if (url.endsWith('/text') || url.endsWith('/mesh-send')) {
      if (textError) { textError = false; throw new Error('response lost'); }
      if (pendingText) return pendingText;
      return response({delivered:true});
    }
    if (url === '/api/health') return response({ ok: true, ...health });
    if (url.includes('/transcript')) {
      if (transcriptError) throw Object.assign(new Error('unavailable'), transcriptError);
      return response(transcript);
    }
    if (url.endsWith('/prompt')) {
      if (init && init.method === 'POST') { prompt = null; return response({ answered: 1 }); }
      return response({ prompt, preview });
    }
    if (url.endsWith('/questions')) return response({ question });
    if (url.includes('/questions/') && url.endsWith('/answer')) return response({ answered: true });
    if (url.endsWith('/models')) return pendingModels || response(models);
    if (url.endsWith('/effort')) {
      if (init && init.method === 'POST') return response({ message: 'Set effort level to low (this session only)', session_only: true });
      return response({ levels: ['low', 'medium', 'high'], current: 'high' });
    }
    if (url.endsWith('/model') && modelError) return { ok: false, status: 409, statusText: 'Conflict', text: async () => JSON.stringify({ error: modelError }) };
    if (url.endsWith('/model')) return response({ cli: models.cli, delivered: true, message: 'Model changed to glm-5 medium for this session only', session_only: true });
    return response({ text: 'shell screen' });
  };
  vm.runInNewContext(source, { document, window, fetch, console, URL, Date, Promise, Map, Set });
  return {
    nodes, requests, storage, session, bodies, document, copied, markup, location,
    focusIn(target) { documentListeners.get('focusin')?.({ target }); },
    focusOut(target, relatedTarget = null) { documentListeners.get('focusout')?.({ target, relatedTarget }); },
    async open(id) {
      window.history.pushState(null, '', `/t/${id}`);
      windowListeners.get('popstate')();
      await settle();
    },
    rows() {
      return this.nodes.get('picker-list').children.map(node => node.className === 'picker-heading'
        ? `# ${node.textContent}` : node.children[1].textContent);
    },
    tap(name) {
      this.nodes.get('picker-list').children
        .find(node => node.className === 'picker-row' && node.children[1].textContent === name).dispatch('click');
    },
    failText() { textError = true; },
    expireReads(ms = 10000) { for (const timer of [...timers.values()]) { if (timer.ms === ms) timer.callback(); } },
    pauseModels() {
      let resolve;
      pendingModels = new Promise(done => { resolve = done; });
      return () => { pendingModels = null; resolve(response(models)); };
    },
    pauseText() {
      let resolve;
      pendingText = new Promise(done => { resolve = done; });
      return () => { pendingText = null; resolve(response({delivered:true})); };
    },
    setCommands(next) { commands = next; },
    setCommandWarning(next) { commandWarning = next; },
    failModel(error) { modelError = error; },
    setTranscript(next) { transcript = next; },
    setPrompt(next) { prompt = next; },
    setQuestion(next) { question = next; },
    setPreview(next) { preview = next; },
    failTranscript(error) { transcriptError = error; },
    failCommands() { commandError = true; },
    pauseCommands() {
      let resolve;
      pendingCommands = new Promise(done => { resolve = done; });
      return items => { pendingCommands = null; resolve(response({items})); };
    },
    setTargets(next) { targets = next; },
    failTargets() { targetsError = new Error('network unavailable'); },
    tick() { intervals.get(2000)(); },
    pauseTargetsBody() {
      let resolve;
      pendingTargetsBody = new Promise(done => { resolve = done; });
      return next => { pendingTargetsBody = null; resolve(JSON.stringify({targets:next})); };
    },
    pauseTargets() {
      let resolve;
      pendingTargets = new Promise(done => { resolve = done; });
      return next => { pendingTargets = null; resolve(response({ targets: next })); };
    },
  };
}

const pane = (chat_capable, surface_id = 'pane-1') => ({ surface_id, kind: 'pane', chat_capable, keys: 'safe', agent_cli: chat_capable ? 'claude' : '', cwd: '/project' });
const settle = () => new Promise(resolve => setImmediate(resolve));

for (const cli of ['claude', 'codex']) {
  test(`late ${cli} detection switches the same pane to Chat`, async () => {
    const app = page([pane(false)]);
    await settle();
    assert.equal(app.nodes.get('chat').hidden, true);
    app.setTargets([{ ...pane(true), agent_cli: cli }]);
    app.tick();
    await settle();
    assert.equal(app.nodes.get('view-switch').hidden, false);
    assert.equal(app.nodes.get('chat').hidden, false);
    assert.equal(app.nodes.get('screen-wrap').hidden, true);
    assert.ok(app.requests.some(url => url.includes('/transcript')));
  });
}

test('a chat keeps its entries when the daemon says they did not change', async () => {
  const app = page([pane(true)]);
  const asked = () => app.requests.filter(url => url.includes('/transcript')).at(-1);
  const poll = async next => { app.setTranscript(next); app.tick(); await settle(); };
  const entries = [
    {id: 'q', kind: 'said', speaker: 'person', text: 'question'},
    {id: 'a', kind: 'answered', text: 'answer'},
  ];
  await settle();
  await poll({entries, running: true, in_flight: true, revision: 'r1'});
  const list = app.nodes.get('chat-list');
  const shown = [...list.children];
  const words = () => list.children.map(nodeText);
  const before = words();
  assert.match(before[0], /question/);
  assert.match(before[1], /answer/);
  assert.equal(shown.length, 2);
  assert.equal(app.nodes.get('interrupt').hidden, false);
  await poll({unchanged: true, running: true, in_flight: false, revision: 'r1'});
  assert.match(asked(), /[?&]have=r1$/);
  assert.equal(list.children.length, 2);
  assert.equal(list.children[0], shown[0]);
  assert.deepEqual(words(), before);
  assert.equal(app.nodes.get('interrupt').hidden, true);
  await poll({entries: entries.slice(1), running: true, revision: 'r2'});
  assert.equal(list.children.length, 1);
  await poll({unchanged: true, running: true, revision: 'r2'});
  assert.match(asked(), /[?&]have=r2$/);
  assert.equal(list.children.length, 1);
  assert.deepEqual(words(), before.slice(1));
});

test('view switches refresh content while the page is hidden', async () => {
  const app = page([pane(true)]);
  await settle();
  app.document.hidden = true;
  assert.equal(app.nodes.get('screen').textContent, '');
  app.nodes.get('view-terminal').dispatch('click');
  await settle();
  assert.equal(app.nodes.get('screen').textContent, 'shell screen');
  const before = app.requests.filter(url => url.includes('/transcript')).length;
  app.nodes.get('view-chat').dispatch('click');
  await settle();
  assert.ok(app.requests.filter(url => url.includes('/transcript')).length > before);
});

test('a view switch refreshes content during an outstanding target poll', async () => {
  const app = page([pane(true)]);
  await settle();
  app.document.hidden = true;
  const release = app.pauseTargets();
  app.nodes.get('refresh').dispatch('click');
  app.nodes.get('view-terminal').dispatch('click');
  await settle();
  assert.equal(app.nodes.get('screen').textContent, 'shell screen');
  release([pane(true)]);
  await settle();
});

test('explicit Term preference survives detection', async () => {
  const app = page([pane(false)], { 'term-mesh-view:pane-1': 'terminal' });
  await settle();
  app.setTargets([pane(true)]);
  app.tick();
  await settle();
  assert.equal(app.nodes.get('chat').hidden, true);
  assert.equal(app.nodes.get('view-switch').hidden, false);
});

test('shell stays in Terminal', async () => {
  const app = page([pane(false)]);
  await settle();
  app.tick();
  await settle();
  assert.equal(app.nodes.get('view-switch').hidden, true);
  assert.equal(app.nodes.get('chat').hidden, true);
  assert.equal(app.requests.filter(url => url.includes('/transcript')).length, 0);
});

test('manual Term selection survives capability loss and recovery', async () => {
  const app = page([pane(true)]);
  await settle();
  app.nodes.get('view-terminal').dispatch('click');
  assert.equal(app.storage.get('term-mesh-view:pane-1'), 'terminal');
  app.setTargets([pane(false)]);
  app.tick();
  await settle();
  app.setTargets([pane(true)]);
  app.tick();
  await settle();
  assert.equal(app.nodes.get('chat').hidden, true);
  app.nodes.get('view-chat').dispatch('click');
  assert.equal(app.nodes.get('chat').hidden, false);
});

test('failed capability lookup reports an error and the next poll recovers', async () => {
  const app = page([pane(false)]);
  await settle();
  app.failTargets();
  app.tick();
  await settle();
  assert.match(app.nodes.get('status').textContent, /network unavailable/);
  assert.equal(app.nodes.get('refresh').disabled, false);
  app.setTargets([pane(true)]);
  app.tick();
  await settle();
  assert.equal(app.nodes.get('chat').hidden, false);
});

test('lost capability returns to Terminal and detection restores Chat', async () => {
  const app = page([pane(true)]);
  await settle();
  app.setTargets([pane(false)]);
  app.tick();
  await settle();
  assert.equal(app.nodes.get('chat').hidden, true);
  assert.equal(app.nodes.get('view-switch').hidden, true);
  app.setTargets([pane(true)]);
  app.tick();
  await settle();
  assert.equal(app.nodes.get('chat').hidden, false);
});

test('overlapping polls share a request and a late reply does not steal the selection', async () => {
  const app = page([pane(false), pane(true, 'pane-2')]);
  await settle();
  const lists = () => app.requests.filter(url => url.startsWith('/api/targets?')).length;
  const release = app.pauseTargets();
  const before = lists();
  app.tick();
  app.tick();
  assert.equal(lists(), before + 1);
  await app.open('pane-2');
  release([pane(true), pane(true, 'pane-2')]);
  await settle();
  app.tick();
  await settle();
  assert.equal(app.location.pathname, '/t/pane-2');
  assert.equal(app.requests.filter(url => url.includes('/targets/')).at(-1).includes('pane-2'), true);
  assert.equal(app.nodes.get('chat').hidden, false);
});

test('slash opens a searchable command and skill picker without sending', async () => {
  const app = page([pane(true)]);
  await settle();
  const input = app.nodes.get('text');
  input.value = '/';
  input.dispatch('input');
  await settle();
  assert.equal(app.nodes.get('command-picker').hidden, false);
  assert.ok(app.requests.some(url => url.endsWith('/commands')));
  assert.equal(app.nodes.get('command-list').children.length, 3);
  const search = app.nodes.get('command-search');
  search.value = '배포';
  search.dispatch('input');
  assert.equal(app.nodes.get('command-list').children.length, 1);
  app.nodes.get('command-list').children[0].dispatch('click');
  assert.equal(input.value, '/deploy ');
  assert.equal(app.nodes.get('command-picker').hidden, true);
  assert.equal(app.requests.some(url => url.endsWith('/text')), false);
});

test('picker ranks a name match above a description match', async () => {
  const app = page([pane(true)]);
  await settle();
  app.setCommands([
    {name:'cso', invocation:'/cso', kind:'skill', description:'threat model audit', source:'user', selectable:true},
    {name:'model', invocation:'/model', kind:'command', description:'모델 선택', source:'builtin', selectable:true},
  ]);
  app.nodes.get('commands-toggle').dispatch('click');
  await settle();
  app.nodes.get('command-search').value = '/model';
  app.nodes.get('command-search').dispatch('input');
  const rows = app.nodes.get('command-list').children;
  assert.equal(rows.length, 2);
  app.nodes.get('command-list').children[0].dispatch('click');
  assert.equal(app.nodes.get('text').value, '/model ');
});

test('choosing /model opens the model sheet instead of typing the command', async () => {
  const app = page([{ ...pane(true), agent_cli: 'codex' }]);
  await settle();
  app.setCommands([{name:'model', invocation:'/model', kind:'command', description:'모델 선택', source:'builtin', selectable:true, action:'pick_model'}]);
  app.nodes.get('text').value = '';
  app.nodes.get('commands-toggle').dispatch('click');
  await settle();
  app.nodes.get('command-list').children[0].dispatch('click');
  await settle();
  assert.equal(app.nodes.get('text').value, '', 'nothing is typed into the composer');
  assert.equal(app.nodes.get('model-picker').hidden, false);
  assert.ok(app.requests.some(url => url.endsWith('/models')));
  const rows = app.nodes.get('model-list').children;
  assert.equal(rows.length, 2);
  rows[0].dispatch('click');
  await settle();
  assert.deepEqual(app.bodies.at(-1), ['/api/targets/pane-1/model', { model: 'GLM 5' }]);
  assert.equal(app.nodes.get('model-picker').hidden, true);
  assert.match(app.nodes.get('send-status').textContent, /this session only/);
  assert.equal(app.requests.some(url => url.endsWith('/text')), false);
});

test('a running turn waiting on approval shows the question and answers it by number', async () => {
  const app = page([pane(true)]);
  app.setTranscript({ entries: [{ id: 'u1', kind: 'said', speaker: 'person', text: 'make b.txt' }], running: true, in_flight: true });
  app.setPrompt({ question: 'Do you want to proceed?', context: ['Bash command', 'touch b.txt'], fingerprint: 'fp-1',
    options: [{ index: 1, label: 'Yes' }, { index: 2, label: 'No' }] });
  await settle();
  app.tick();
  await settle();
  await settle();
  assert.equal(app.nodes.get('prompt-card').hidden, false);
  assert.equal(app.nodes.get('prompt-question').textContent, 'Do you want to proceed?');
  assert.equal(app.nodes.get('prompt-context').textContent, 'Bash command\ntouch b.txt');
  const buttons = app.nodes.get('prompt-options').children;
  assert.equal(buttons.length, 2);
  buttons[1].dispatch('click');
  await settle();
  assert.deepEqual(app.bodies.at(-1), ['/api/targets/pane-1/prompt', { fingerprint: 'fp-1', index: 2 }]);
  assert.equal(app.nodes.get('prompt-card').hidden, true);
});

test('a captured Claude question posts structured selections and shows stale state', async () => {
  const app = page([pane(true)]);
  app.setQuestion({ id: 'question-1', fingerprint: 'question-fp', questions: [
    { question: 'Choose', options: [{ label: 'Safe' }, { label: 'Fast' }] },
    { question: 'Extras', multi_select: true, options: [{ label: 'Logs' }, { label: 'Tests' }] },
  ]});
  await settle();
  app.tick();
  await settle();
  await settle();
  assert.equal(app.nodes.get('question-card').hidden, false);
  assert.equal(app.nodes.get('question-title').textContent, 'Choose\nExtras');
  const otherFields = app.nodes.get('question-options').children.filter(node => node.placeholder === 'Other answer');
  otherFields[0].value = 'custom';
  app.nodes.get('question-submit').dispatch('click');
  await settle();
  assert.match(app.nodes.get('question-status').textContent, /each question/);
  const app2 = page([pane(true)]);
  app2.setQuestion({ id: 'question-2', fingerprint: 'question-fp-2', questions: [{ question: 'Choose', options: [{label:'Safe'}] }] });
  await settle(); app2.tick(); await settle(); await settle();
  app2.nodes.get('question-options').querySelectorAll = selector => selector.includes('input') ? [{value:'1', checked:true}] : [];
  app2.nodes.get('question-options').children[0].children[0].dispatch('change');
  app2.nodes.get('question-submit').dispatch('click');
  await settle();
  const sent = app2.bodies.find(([url]) => url.endsWith('/questions/question-2/answer'));
  assert.deepEqual(sent, ['/api/targets/pane-1/questions/question-2/answer', {fingerprint:'question-fp-2',answers:[{question_index:0,selected:[1]}]}]);
});

test('Other answers stay with their question and retain multiSelect choices', async () => {
  const app = page([pane(true)]);
  app.setQuestion({ id: 'question-other', fingerprint: 'question-other-fp', questions: [
    { question: 'Extras', multi_select: true, options: [{label:'Logs'}, {label:'Tests'}] },
    { question: 'Mode', options: [{label:'Safe'}] },
  ]});
  await settle(); app.tick(); await settle(); await settle();
  const options = app.nodes.get('question-options');
  options.querySelectorAll = selector => {
    if (selector.includes('question-0')) return [{value:'1', checked:true}];
    if (selector.includes('question-1')) return [{value:'1', checked:true}];
    return options.children.filter(child => child.attributes?.['data-question-other'] === selector.match(/"(\d+)"/)?.[1]);
  };
  options.children[0].children[0].dispatch('change');
  options.children[3].children[0].dispatch('change');
  const otherFields = options.children.filter(node => node.placeholder === 'Other answer');
  otherFields[0].value = 'custom extras';
  otherFields[1].value = 'custom mode';
  app.nodes.get('question-submit').dispatch('click');
  await settle();
  const sent = app.bodies.find(([url]) => url.endsWith('/questions/question-other/answer'));
  assert.deepEqual(sent[1].answers, [
    {question_index:0,selected:[1,3],other:'custom extras'},
    {question_index:1,selected:[2],other:'custom mode'},
  ]);
});

test('an idle chat never asks the terminal for a prompt', async () => {
  const app = page([pane(true)]);
  app.setTranscript({ entries: [], running: true, in_flight: false });
  await settle();
  app.tick();
  await settle();
  assert.equal(app.requests.some(url => url.endsWith('/prompt')), false);
});

test('choosing /effort opens the effort sheet and posts the level', async () => {
  const app = page([pane(true)]);
  await settle();
  app.setCommands([{name:'effort', invocation:'/effort', kind:'command', description:'추론 강도', source:'builtin', selectable:true, action:'pick_effort'}]);
  app.nodes.get('commands-toggle').dispatch('click');
  await settle();
  app.nodes.get('command-list').children[0].dispatch('click');
  await settle();
  assert.ok(app.requests.some(url => url.endsWith('/effort')));
  assert.equal(app.nodes.get('model-title').textContent, 'Reasoning effort');
  const rows = app.nodes.get('model-list').children;
  assert.equal(rows.length, 3);
  rows[0].dispatch('click');
  await settle();
  assert.deepEqual(app.bodies.at(-1), ['/api/targets/pane-1/effort', { level: 'low' }]);
});

test('a menu command is sent and the view switches to the terminal', async () => {
  const app = page([pane(true)]);
  await settle();
  app.setCommands([{name:'resume', invocation:'/resume', kind:'command', description:'이어가기', source:'builtin', selectable:true, action:'terminal'}]);
  app.nodes.get('commands-toggle').dispatch('click');
  await settle();
  app.nodes.get('command-list').children[0].dispatch('click');
  assert.equal(app.nodes.get('text').value, '/resume ');
  app.nodes.get('send-form').dispatch('submit');
  await settle();
  await settle();
  assert.equal(app.storage.get('term-mesh-view:pane-1'), 'terminal');
  assert.equal(app.nodes.get('chat').hidden, true);
});

test('a tagged dev app names itself in the header', async () => {
  const app = page([pane(true)], {}, { tag: 'mobmodel' });
  await settle();
  await settle();
  assert.equal(app.nodes.get('build-tag').hidden, false);
  assert.equal(app.nodes.get('build-tag').textContent, 'DEV mobmodel');
});

test('a fresh session reads as waiting for its first message, not as an error', async () => {
  const app = page([pane(true)]);
  app.failTranscript({ code: 'session_unavailable' });
  await settle();
  app.tick();
  await settle();
  assert.match(app.nodes.get('status').textContent, /first message/);
  assert.equal(app.nodes.get('status').classList.contains('error'), false);
});

test('the first turn of a fresh session still shows the live screen', async () => {
  const app = page([pane(true)]);
  app.failTranscript({ code: 'session_unavailable' });
  app.setPreview(['⏺ TCP slow start는']);
  await settle();
  app.tick();
  await settle();
  await settle();
  assert.ok(app.requests.some(url => url.endsWith('/prompt')));
  assert.equal(app.nodes.get('chat-live').hidden, false);
});

function find(node, predicate) {
  if (predicate(node)) return node;
  for (const child of node.children || []) {
    const hit = find(child, predicate);
    if (hit) return hit;
  }
  return null;
}

test('a running turn shows what the terminal is streaming', async () => {
  const app = page([pane(true)]);
  app.setTranscript({ entries: [], running: true, in_flight: true });
  app.setPreview(['⏺ Reading files', '✻ Thinking… (esc to interrupt)']);
  await settle();
  app.tick();
  await settle();
  await settle();
  assert.equal(app.nodes.get('chat-live').hidden, false);
  assert.match(app.nodes.get('chat-live').textContent, /Thinking/);
});

test('a turn that ends while the page is hidden marks the tab title', async () => {
  const app = page([pane(true)]);
  app.setTranscript({ entries: [], running: true, in_flight: true });
  await settle();
  app.tick();
  await settle();
  app.document.hidden = true;
  app.setTranscript({ entries: [{ id: 'a1', kind: 'answered', text: 'done' }], running: true, in_flight: false });
  app.tick();
  await settle();
  assert.ok(app.document.title.startsWith('✓ '), app.document.title);
});

test('code blocks in an answer get a copy button', async () => {
  const app = page([pane(true)]);
  app.setTranscript({ entries: [{ id: 'a1', kind: 'answered', text: 'run:\n```sh\nmake test\n```' }], running: true, in_flight: false });
  await settle();
  app.tick();
  await settle();
  const copy = find(app.nodes.get('chat-list'), node => node.className === 'md-code-copy');
  assert.ok(copy, 'copy button rendered');
  copy.dispatch('click');
  await settle();
  assert.deepEqual(app.copied, ['make test']);
});

test('Codex skill selection uses dollar invocation and preserves the draft', async () => {
  const app = page([{ ...pane(true), agent_cli: 'codex' }]);
  await settle();
  app.setCommands([{name:'rc', invocation:'$rc', kind:'skill', description:'모바일 원격 제어', source:'user', selectable:true}]);
  app.nodes.get('text').value = 'on';
  app.nodes.get('commands-toggle').dispatch('click');
  await settle();
  app.nodes.get('command-list').children[0].dispatch('click');
  assert.equal(app.nodes.get('text').value, '$rc on');
});

test('picker filters by kind and reports an empty search', async () => {
  const app = page([pane(true)]);
  await settle();
  app.nodes.get('commands-toggle').dispatch('click');
  await settle();
  app.nodes.get('command-filter-skills').dispatch('click');
  assert.equal(app.nodes.get('command-list').children.length, 2);
  app.nodes.get('command-search').value = 'missing';
  app.nodes.get('command-search').dispatch('input');
  assert.equal(app.nodes.get('command-list').children.length, 0);
  assert.match(app.nodes.get('command-status').textContent, /No results/);
});

test('picker keyboard selection and Escape do not submit the draft', async () => {
  const app = page([pane(true)]);
  await settle();
  const input = app.nodes.get('text');
  input.value = '/';
  input.dispatch('input');
  await settle();
  input.dispatch('keydown', {key:'ArrowDown'});
  input.dispatch('keydown', {key:'Tab'});
  assert.equal(input.value, '/rc ');
  app.nodes.get('commands-toggle').dispatch('click');
  await settle();
  app.nodes.get('command-search').dispatch('keydown', {key:'Escape'});
  assert.equal(app.nodes.get('command-picker').hidden, true);
  assert.equal(app.requests.some(url => url.endsWith('/text')), false);
});

test('shell never opens a command picker', async () => {
  const app = page([pane(false)]);
  await settle();
  app.nodes.get('text').value = '/';
  app.nodes.get('text').dispatch('input');
  assert.equal(app.nodes.get('commands-toggle').hidden, true);
  assert.equal(app.requests.some(url => url.endsWith('/commands')), false);
});

test('catalog errors are visible and retry loads the list', async () => {
  const app = page([pane(true)]);
  await settle();
  app.failCommands();
  app.nodes.get('commands-toggle').dispatch('click');
  await settle();
  assert.match(app.nodes.get('command-status').textContent, /Couldn't load the list/);
  app.nodes.get('command-status').children[0].dispatch('click');
  await settle();
  assert.equal(app.nodes.get('command-list').children.length, 3);
});

test('a late catalog response cannot reopen a picker after switching targets', async () => {
  const app = page([pane(true), pane(true, 'pane-2')]);
  await settle();
  const release = app.pauseCommands();
  app.nodes.get('commands-toggle').dispatch('click');
  await app.open('pane-2');
  release([{name:'stale',invocation:'/stale',kind:'skill',selectable:true}]);
  await settle();
  assert.equal(app.nodes.get('command-picker').hidden, true);
  app.nodes.get('commands-toggle').dispatch('click');
  await settle();
  assert.equal(app.nodes.get('command-list').children.length, 3);
});

test('dollar prefix lists skills and disabled commands cannot be selected', async () => {
  const app = page([{...pane(true),agent_cli:'codex'}]);
  await settle();
  app.setCommands([
    {name:'model',invocation:'/model',kind:'command',selectable:false,reason:'Terminal only'},
    {name:'rc',invocation:'$rc',kind:'skill',selectable:true},
  ]);
  app.nodes.get('text').value = '$';
  app.nodes.get('text').dispatch('input');
  await settle();
  assert.equal(app.nodes.get('command-list').children.length, 1);
  app.nodes.get('command-filter-all').dispatch('click');
  assert.equal(app.nodes.get('command-list').children.length, 2);
  app.nodes.get('command-list').children[0].dispatch('click');
  assert.equal(app.nodes.get('text').value, '$');
  assert.equal(app.requests.some(url => url.endsWith('/text')), false);
});

for (const activity of [{in_flight:true}, {thinking:true}]) {
  test(`spinner follows active turns: ${JSON.stringify(activity)}`, async () => {
    const app = page([pane(true)]);
    await settle();
    const status = app.nodes.get('chat-state');
    assert.equal(status.classList.contains('is-working'), false);
    app.setTranscript({entries:[], running:true, ...activity});
    app.tick();
    await settle();
    assert.equal(status.classList.contains('is-working'), true);
    app.setTranscript({entries:[], running:true});
    app.tick();
    await settle();
    assert.equal(status.classList.contains('is-working'), false);
  });
}

test('spinner is visible for read-only chat and resets when changing panes', async () => {
  const app = page([{...pane(true), keys:'none'}, pane(false,'pane-2')]);
  await settle();
  app.setTranscript({entries:[],running:true,in_flight:true});
  app.tick();
  await settle();
  assert.equal(app.nodes.get('interrupt').hidden, true);
  assert.equal(app.nodes.get('chat-state').classList.contains('is-working'), true);
  await app.open('pane-2');
  assert.equal(app.nodes.get('chat-state').classList.contains('is-working'), false);
});


test('a delayed send preserves the next draft and rejects concurrent submissions', async () => {
  const app = page([pane(true)]);
  await settle();
  const finish = app.pauseText();
  app.nodes.get('text').value = 'first';
  app.nodes.get('send-form').dispatch('submit');
  app.nodes.get('send-form').dispatch('submit');
  assert.equal(app.bodies.filter(([url]) => url.endsWith('/text')).length, 1);
  app.nodes.get('text').value = 'next draft';
  finish();
  await settle();
  assert.equal(app.nodes.get('text').value, 'next draft');
  assert.equal(app.nodes.get('send').disabled, false);
});

test('a successful send clears its unchanged draft after switching panes', async () => {
  const app = page([pane(true), pane(true, 'pane-2')]);
  await settle();
  const finish = app.pauseText();
  app.nodes.get('text').value = 'first';
  app.nodes.get('send-form').dispatch('submit');
  await app.open('pane-2');
  finish();
  await settle();
  assert.equal(app.nodes.get('text').value, '');
  assert.notEqual(app.nodes.get('send-status').textContent, 'sending…');
  await app.open('pane-1');
  app.nodes.get('send-form').dispatch('submit');
  assert.equal(app.bodies.filter(([url]) => url.endsWith('/text')).length, 1);
});

test('a successful send preserves a new draft on another pane', async () => {
  const app = page([pane(true), pane(true, 'pane-2')]);
  await settle();
  const finish = app.pauseText();
  app.nodes.get('text').value = 'first';
  app.nodes.get('send-form').dispatch('submit');
  await app.open('pane-2');
  app.nodes.get('text').value = 'another pane draft';
  finish();
  await settle();
  assert.equal(app.nodes.get('text').value, 'another pane draft');
  assert.notEqual(app.nodes.get('send-status').textContent, 'sending…');
});

test('retrying the same message reuses its request ID', async () => {
  const app = page([pane(true)]);
  await settle();
  app.nodes.get('text').value = 'retry';
  app.failText();
  app.nodes.get('send-form').dispatch('submit');
  await settle();
  app.nodes.get('send-form').dispatch('submit');
  await settle();
  const sent = app.bodies.filter(([url]) => url.endsWith('/text'));
  assert.equal(sent.length, 2);
  assert.equal(sent[0][1].request_id, sent[1][1].request_id);
  assert.equal(app.nodes.get('text').value, '');
});

for (const [cli, command] of [['codex', '/model'], ['claude', '/model'], ['claude', '/effort']]) {
  test(`typed ${cli} ${command} opens its picker`, async () => {
    const app = page([{...pane(true), agent_cli:cli}]);
    await settle();
    app.nodes.get('text').value = command;
    app.nodes.get('send-form').dispatch('submit');
    await settle();
    assert.equal(app.nodes.get('model-picker').hidden, false);
    assert.equal(app.bodies.filter(([url]) => url.endsWith('/text')).length, 0);
  });
}

test('a stalled read times out and a later poll recovers', async () => {
  const app = page([pane(true)]);
  await settle();
  const finish = app.pauseTargets();
  app.tick();
  assert.equal(app.nodes.get('refresh').disabled, true);
  app.expireReads();
  await settle();
  assert.equal(app.nodes.get('refresh').disabled, false);
  assert.match(app.nodes.get('status').textContent, /connection is slow/);
  finish([pane(true)]);
  await settle();
  app.tick();
  await settle();
  assert.equal(app.nodes.get('refresh').disabled, false);
  assert.doesNotMatch(app.nodes.get('status').textContent, /connection is slow/);
});


test('a stalled response body also times out', async () => {
  const app = page([pane(true)]);
  await settle();
  const finish = app.pauseTargetsBody();
  app.tick();
  await settle();
  app.expireReads();
  await settle();
  assert.equal(app.nodes.get('refresh').disabled, false);
  assert.match(app.nodes.get('status').textContent, /connection is slow/);
  finish([pane(true)]);
  await settle();
});

test('editing a failed message allocates a new request ID', async () => {
  const app = page([pane(true)]);
  await settle();
  app.nodes.get('text').value = 'original';
  app.failText();
  app.nodes.get('send-form').dispatch('submit');
  await settle();
  app.nodes.get('text').value = 'edited';
  app.nodes.get('send-form').dispatch('submit');
  await settle();
  const sent = app.bodies.filter(([url]) => url.endsWith('/text'));
  assert.notEqual(sent[0][1].request_id, sent[1][1].request_id);
});


test('inline model arguments remain text input', async () => {
  const app = page([pane(true)]);
  await settle();
  app.nodes.get('text').value = '/model custom-id';
  app.nodes.get('send-form').dispatch('submit');
  await settle();
  const sent = app.bodies.filter(([url]) => url.endsWith('/text'));
  assert.equal(sent[0][1].text, '/model custom-id');
  assert.equal(app.nodes.get('model-picker').hidden, true);
});

test('a native agent does not open the terminal model picker', async () => {
  const app = page([{...pane(true), kind:'agent', agent_name:'worker'}]);
  await settle();
  app.nodes.get('text').value = '/model';
  app.nodes.get('send-form').dispatch('submit');
  await settle();
  assert.equal(app.nodes.get('model-picker').hidden, true);
  assert.equal(app.bodies.filter(([url]) => url.endsWith('/mesh-send')).length, 1);
  assert.equal(app.bodies.filter(([url]) => url.endsWith('/text')).length, 0);
  assert.match(app.nodes.get('relay-origin').textContent, /peer owner/);
});


test('Chat polls skip the hidden terminal grid but keep approval updates', async () => {
  const app = page([pane(true)]);
  app.setTranscript({entries:[], running:true, in_flight:true});
  await settle();
  app.tick();
  await settle();
  assert.equal(app.requests.some(url => url.includes('/screen?')), false);
  assert.ok(app.requests.some(url => url.endsWith('/prompt')));
  app.nodes.get('view-terminal').dispatch('click');
  app.tick();
  await settle();
  assert.ok(app.requests.some(url => url.includes('/screen?')));
});

test('a slow menu read outlasts the ordinary read budget', async () => {
  const app = page([pane(true)]);
  await settle();
  const finish = app.pauseModels();
  app.nodes.get('text').value = '/model';
  app.nodes.get('send-form').dispatch('submit');
  app.expireReads();
  await settle();
  assert.doesNotMatch(app.nodes.get('model-status').textContent, /slow/);
  finish();
  await settle();
  assert.equal(app.nodes.get('model-list').children.length, 2);
});

test('a stalled menu read reports its own timeout', async () => {
  const app = page([pane(true)]);
  await settle();
  const finish = app.pauseModels();
  app.nodes.get('text').value = '/model';
  app.nodes.get('send-form').dispatch('submit');
  app.expireReads(30000);
  await settle();
  assert.match(app.nodes.get('model-status').textContent, /slow/);
  finish();
  await settle();
});


test('a stalled send releases the composer and keeps the retry ID', async () => {
  const app = page([pane(true)]);
  await settle();
  const finish = app.pauseText();
  app.nodes.get('text').value = 'retry after timeout';
  app.nodes.get('send-form').dispatch('submit');
  app.expireReads();
  await settle();
  assert.equal(app.nodes.get('send').disabled, false);
  assert.equal(app.nodes.get('text').value, 'retry after timeout');
  assert.match(app.nodes.get('send-status').textContent, /Couldn't confirm the send/);
  app.nodes.get('send-form').dispatch('submit');
  const sent = app.bodies.filter(([url]) => url.endsWith('/text'));
  assert.equal(sent.length, 2);
  assert.equal(sent[0][1].request_id, sent[1][1].request_id);
  finish();
  await settle();
  assert.equal(app.nodes.get('text').value, '');
});

for (const answered of [true, false]) {
  test(`an unanswered send keeps its request ID across ${answered ? 'an answered' : 'another unanswered'} send to another pane`, async () => {
    const app = page([pane(true), pane(true, 'pane-2')]);
    await settle();
    const ids = id => app.bodies.filter(([url]) => url === `/api/targets/${id}/text`).map(([, body]) => body.request_id);
    const send = async text => {
      if (text !== undefined) app.nodes.get('text').value = text;
      app.nodes.get('send-form').dispatch('submit');
      await settle();
    };
    app.failText();
    await send('first');
    await app.open('pane-2');
    if (!answered) app.failText();
    await send('second');
    await app.open('pane-1');
    assert.equal(app.nodes.get('text').value, 'first');
    await send();
    assert.equal(ids('pane-1').length, 2);
    assert.equal(new Set(ids('pane-1')).size, 1);
    await send('first');
    assert.equal(ids('pane-1').length, 3);
    assert.equal(new Set(ids('pane-1')).size, 2, 'a confirmed send does not lend its ID to a repeat');
    await app.open('pane-2');
    await send('second');
    assert.equal(ids('pane-2').length, 2);
    assert.equal(new Set(ids('pane-2')).size, answered ? 2 : 1);
  });
}

test('an edited message gets a new request ID after a send to another pane', async () => {
  const app = page([pane(true), pane(true, 'pane-2')]);
  await settle();
  for (const [id, text, lost] of [['pane-1', 'original', true], ['pane-2', 'other', false], ['pane-1', 'edited', false]]) {
    await app.open(id);
    app.nodes.get('text').value = text;
    if (lost) app.failText();
    app.nodes.get('send-form').dispatch('submit');
    await settle();
  }
  const sent = app.bodies.filter(([url]) => url.endsWith('/text')).map(([, body]) => body.request_id);
  assert.equal(new Set(sent).size, 3);
});

test('the page remembers unanswered sends for a limited number of panes', async () => {
  const panes = Array.from({ length: 33 }, (_, index) => pane(true, `pane-${index + 1}`));
  const app = page(panes);
  await settle();
  const send = async id => {
    const sends = () => app.bodies.filter(([url]) => url === `/api/targets/${id}/text`);
    await app.open(id);
    app.nodes.get('text').value = 'lost';
    app.failText();
    const before = sends().length;
    app.nodes.get('send-form').dispatch('submit');
    await settle();
    assert.equal(sends().length, before + 1);
    return sends().at(-1)[1].request_id;
  };
  const first = [];
  for (const { surface_id } of panes) first.push(await send(surface_id));
  assert.equal(await send('pane-33'), first[32]);
  assert.equal(await send('pane-2'), first[1]);
  assert.notEqual(await send('pane-1'), first[0]);
});

const sentTo = (app, id) => app.bodies.filter(([url]) => url === `/api/targets/${id}/text`).map(([, body]) => body);
const type = (app, text) => {
  app.nodes.get('text').value = text;
  app.nodes.get('text').dispatch('input');
};
const submit = async app => { app.nodes.get('send-form').dispatch('submit'); await settle(); };
const reload = async (app, panes, options = {}) => {
  const next = page(panes, Object.fromEntries(app.storage), {}, { session: app.session, ...options });
  await settle();
  return next;
};

for (const lost of ['an error', 'a reload']) {
  test(`a send that lost its answer to ${lost} keeps its request ID after a reload`, async () => {
    const panes = [pane(true), pane(true, 'pane-2')];
    const app = page(panes);
    await settle();
    type(app, 'run it');
    if (lost === 'an error') app.failText(); else app.pauseText();
    await submit(app);
    const again = await reload(app, panes);
    assert.equal(again.nodes.get('text').value, 'run it');
    await submit(again);
    assert.equal(sentTo(again, 'pane-1')[0].request_id, sentTo(app, 'pane-1')[0].request_id);
    assert.equal(again.nodes.get('text').value, '');
    const last = await reload(again, panes);
    assert.equal(last.nodes.get('text').value, '', 'an answered send leaves no draft');
    type(last, 'run it');
    await submit(last);
    assert.notEqual(sentTo(last, 'pane-1')[0].request_id, sentTo(app, 'pane-1')[0].request_id);
  });
}

test('drafts of several panes survive a reload and a cleared one does not', async () => {
  const panes = [pane(true), pane(true, 'pane-2'), pane(true, 'pane-3')];
  const app = page(panes);
  await settle();
  type(app, 'first');
  await app.open('pane-2');
  type(app, 'second');
  await app.open('pane-3');
  type(app, 'third');
  type(app, '');
  const again = await reload(app, panes);
  const shown = [];
  for (const { surface_id } of panes) {
    await again.open(surface_id);
    shown.push(again.nodes.get('text').value);
  }
  assert.deepEqual(shown, ['first', 'second', '']);
});

test('an edit after a reload gets a new request ID', async () => {
  const panes = [pane(true)];
  const app = page(panes);
  await settle();
  type(app, 'original');
  app.failText();
  await submit(app);
  const again = await reload(app, panes);
  type(again, 'edited');
  await submit(again);
  assert.notEqual(sentTo(again, 'pane-1')[0].request_id, sentTo(app, 'pane-1')[0].request_id);
});

for (const [name, stored] of Object.entries({
  'broken JSON': '{', 'null': 'null', 'a list': '[]', 'wrong types': '{"drafts":{"pane-1":7},"sends":[null,{"target":"pane-1","text":"x"}]}',
  'a wrong shape': '{"drafts":"x","sends":{}}',
})) {
  test(`the page opens with ${name} in its saved drafts`, async () => {
    const app = page([pane(true)], {}, {}, { session: [['term-mesh-unsent', stored]] });
    await settle();
    assert.equal(app.nodes.get('text').value, '');
    type(app, 'x');
    await submit(app);
    assert.equal(sentTo(app, 'pane-1').length, 1);
    assert.ok(sentTo(app, 'pane-1')[0].request_id);
  });
}

for (const [name, block] of Object.entries({
  full: window => { window.sessionStorage.setItem = () => { throw new Error('storage is full'); }; },
  blocked: window => Object.defineProperty(window, 'sessionStorage', { get() { throw new Error('storage is blocked'); } }),
})) {
  test(`a send works with the tab storage ${name}`, async () => {
    const app = page([pane(true)], {}, {}, { sessionStorage: block });
    await settle();
    type(app, 'hello');
    await submit(app);
    assert.equal(sentTo(app, 'pane-1').length, 1);
    assert.equal(app.nodes.get('text').value, '');
  });
}

test('the page source is English and its Korean lives only in the ko table', () => {
  const html = fs.readFileSync(path.join(__dirname, '../Resources/mobile/index.html'), 'utf8');
  assert.doesNotMatch(html, /[가-힣]/);
  const lines = source.split('\n');
  const start = lines.indexOf('  var KO = {');
  const end = lines.indexOf('  };', start);
  assert.ok(start >= 0 && end > start, 'the ko table must exist');
  const outside = lines.filter((line, index) => (index < start || index > end) && /[가-힣]/.test(line));
  assert.deepEqual(outside, []);
});

test('a Korean browser reads the page in Korean', async () => {
  const html = fs.readFileSync(path.join(__dirname, '../Resources/mobile/index.html'), 'utf8');
  const app = page([pane(true)], {}, {}, { html, language: 'ko-KR' });
  app.failTranscript({ code: 'session_unavailable' });
  await settle();
  app.tick();
  await settle();
  assert.equal(app.document.documentElement.lang, 'ko');
  const marked = app.markup.filter(node => 'data-i18n' in node.attributes);
  assert.ok(marked.length > 10);
  for (const node of marked) { assert.match(node.textContent, /[가-힣]/, node.textContent); }
  assert.equal(app.nodes.get('send').textContent, '보내기');
  assert.equal(app.nodes.get('keys-toggle').attributes.title, '빠른 키');
  assert.equal(app.nodes.get('keys').attributes['aria-label'], '빠른 키');
  assert.equal(app.nodes.get('text').placeholder, 'claude에게 보낼 턴…');
  assert.equal(app.nodes.get('status').textContent, '새 세션 · 첫 메시지를 기다리는 중');
  // Nothing after load rewrites these: only localizePage() can make them Korean.
  const search = app.nodes.get('command-search').attributes;
  assert.equal(search.placeholder, '이름이나 설명으로 검색');
  assert.equal(search['aria-label'], '명령·스킬 검색');
  assert.equal(app.nodes.get('model-custom-id').attributes.placeholder, '모델 id 직접 입력');
});

test('any other browser language keeps the English source', async () => {
  const html = fs.readFileSync(path.join(__dirname, '../Resources/mobile/index.html'), 'utf8');
  const app = page([pane(true)], {}, {}, { html, language: 'en-GB' });
  await settle();
  assert.equal(app.document.documentElement.lang, 'en');
  assert.equal(app.nodes.get('send').textContent, 'Send');
  assert.equal(app.nodes.get('text').placeholder, 'Message to claude…');
  assert.equal(app.nodes.get('command-search').attributes.placeholder, 'Search by name or description');
});

// The daemon writes English; the ko table is the only place its Korean lives.
function koTable() {
  const start = source.indexOf('  var KO = {');
  const end = source.indexOf('\n  };', start);
  return vm.runInNewContext('(' + source.slice(start + '  var KO = '.length, end + 4) + ')');
}

test('every literal passed to tr() has a Korean entry', () => {
  const ko = koTable();
  const missing = [];
  for (const match of source.matchAll(/(?<![\w.])tr\(/g)) {
    let depth = 1, i = match.index + match[0].length, quote = null, arg = '';
    for (; i < source.length && depth > 0; i++) {
      const ch = source[i];
      if (quote) { if (ch === '\\') { arg += ch + source[++i]; continue; } if (ch === quote) quote = null; arg += ch; continue; }
      if (ch === "'" || ch === '"') { quote = ch; arg += ch; continue; }
      if (ch === '(' || ch === '{' || ch === '[') depth++;
      if (ch === ')' || ch === '}' || ch === ']') depth--;
      if (depth === 1 && ch === ',') break;
      if (depth > 0) arg += ch;
    }
    // A literal compared with === / !== picks a branch; it is not shown text.
    arg = arg.replace(/(?:===|!==)\s*(?:'(?:[^'\\]|\\.)*'|"(?:[^"\\]|\\.)*")|(?:'(?:[^'\\]|\\.)*'|"(?:[^"\\]|\\.)*")\s*(?:===|!==)/g, '');
    for (const literal of arg.matchAll(/'((?:[^'\\]|\\.)*)'|"((?:[^"\\]|\\.)*)"/g)) {
      const text = (literal[1] ?? literal[2]).replace(/\\(.)/g, '$1');
      if (!(text in ko)) missing.push(text);
    }
  }
  assert.deepEqual(missing, []);
});

test('a Korean browser shows daemon text in Korean and keeps other help as written', async () => {
  const app = page([pane(true)], {}, {}, { language: 'ko-KR' });
  await settle();
  app.setCommands([
    {name:'model', invocation:'/model', kind:'command', description:'Choose a model', source:'builtin', selectable:false, reason:'Use this command in the terminal CLI.'},
    {name:'ship', invocation:'/ship', kind:'skill', description:'Send', source:'user', selectable:true},
  ]);
  app.setCommandWarning('Some skills could not be read. Reopen the list to retry.');
  app.nodes.get('commands-toggle').dispatch('click');
  await settle();
  const rows = app.nodes.get('command-list').children;
  const text = node => [node.textContent, ...node.children.map(text)].join(' ');
  assert.match(text(rows[0]), /터미널 CLI에서 사용하는 명령입니다\./);
  assert.match(text(rows[1]), /Send/, 'a user skill description is not looked up in the ko table');
  assert.doesNotMatch(text(rows[1]), /보내기/);
  assert.match(text(app.nodes.get('command-picker')) + text(app.nodes.get('command-list')) + JSON.stringify([...app.nodes.values()].map(n => n.textContent)), /일부 스킬을 읽지 못했습니다/);
  const search = app.nodes.get('command-search');
  search.value = '모델';
  search.dispatch('input');
  assert.equal(app.nodes.get('command-list').children.length, 1, 'a Korean query matches translated built-in help');
});

test('a server error that wraps another is translated on both levels', async () => {
  const app = page([{ ...pane(true), agent_cli: 'codex' }], {}, {}, { language: 'ko-KR' });
  await settle();
  app.setCommands([{name:'model', invocation:'/model', kind:'command', description:'Choose a model', source:'builtin', selectable:true, action:'pick_model'}]);
  app.failModel({ code: 'screen_unrecognized', message: 'Stopped because the terminal screen was not recognized: The menu could not be closed. Press Esc in the terminal.' });
  app.nodes.get('commands-toggle').dispatch('click');
  await settle();
  app.nodes.get('command-list').children[0].dispatch('click');
  await settle();
  app.nodes.get('model-list').children[0].dispatch('click');
  await settle();
  await settle();
  assert.equal(app.nodes.get('model-status').textContent,
    '바꾸지 못했습니다. screen_unrecognized: 터미널 화면을 알아보지 못해 중단했습니다: 메뉴를 닫지 못했습니다. 터미널에서 Esc를 누르세요.');
});

test('every command catalog failure the daemon sends has a Korean entry', () => {
  const ko = koTable();
  const rust = fs.readFileSync(path.join(__dirname, '../daemon/term-meshd/src/http_mobile.rs'), 'utf8');
  const messages = [...rust.matchAll(/"commands_unavailable",\s*"((?:[^"\\]|\\.)*)"/g)].map((m) => m[1]);
  assert.ok(messages.includes('Codex catalog read failed'), 'the extraction finds the Codex catalog errors');
  assert.deepEqual(messages.filter((m) => !ko[m]), []);
});

for (const [code, message, korean] of [
  ['agent_busy', 'The model can be changed after the response finishes.', '응답이 끝난 뒤에 모델을 바꿀 수 있습니다.'],
  ['composer_not_empty', 'The terminal input box has a draft, so the model was not changed.', '터미널 입력창에 작성 중인 글이 있어 모델을 바꾸지 않았습니다.'],
  ['popup_open', 'Another menu is open in the terminal.', '터미널에 다른 메뉴가 열려 있습니다.'],
]) {
  test(`a Korean page translates the ${code} model error`, async () => {
    const rust = fs.readFileSync(path.join(__dirname, '../daemon/term-meshd/src/mobile_model.rs'), 'utf8');
    assert.ok(rust.includes(JSON.stringify(message)), 'the daemon still sends this text');
    const app = page([{ ...pane(true), agent_cli: 'codex' }], {}, {}, { language: 'ko-KR' });
    await settle();
    app.setCommands([{name:'model', invocation:'/model', kind:'command', description:'Choose a model', source:'builtin', selectable:true, action:'pick_model'}]);
    app.failModel({ code, message });
    app.nodes.get('commands-toggle').dispatch('click');
    await settle();
    app.nodes.get('command-list').children[0].dispatch('click');
    await settle();
    app.nodes.get('model-list').children[0].dispatch('click');
    await settle();
    await settle();
    assert.equal(app.nodes.get('model-status').textContent, `바꾸지 못했습니다. ${code}: ${korean}`);
  });
}

test('an English browser shows daemon text as the daemon wrote it', async () => {
  const app = page([{ ...pane(true), agent_cli: 'codex' }], {}, {}, { language: 'en-US' });
  await settle();
  app.setCommands([{name:'model', invocation:'/model', kind:'command', description:'Choose a model', source:'builtin', selectable:true, action:'pick_model'}]);
  app.failModel({ code: 'unknown_model', message: 'Not in the model list: GLM 5' });
  app.nodes.get('commands-toggle').dispatch('click');
  await settle();
  app.nodes.get('command-list').children[0].dispatch('click');
  await settle();
  app.nodes.get('model-list').children[0].dispatch('click');
  await settle();
  await settle();
  assert.equal(app.nodes.get('model-status').textContent, "Couldn't change it. unknown_model: Not in the model list: GLM 5");
});

const listed = (id, extra = {}) => ({
  ...pane(false, id), title: id, workspace_id: 'w1', workspace_title: 'web', ...extra,
});

test('the root page lists panes by workspace with the waiting one first', async () => {
  const app = page([
    listed('build'),
    listed('api', { workspace_id: 'w2', workspace_title: 'server' }),
    listed('ask', { agent_cli: 'claude', chat_capable: true, attention: { id: 'n1', text: 'Needs your input' } }),
  ], {}, {}, { path: '/' });
  await settle();
  assert.equal(app.nodes.get('picker').hidden, false);
  assert.equal(app.nodes.get('composer').hidden, true);
  assert.deepEqual(app.rows(), ['# Needs attention', 'ask', '# web', 'build', '# server', 'api']);
  app.tap('ask');
  await settle();
  assert.equal(app.location.pathname, '/t/ask');
  assert.equal(app.nodes.get('picker').hidden, true);
  assert.equal(app.nodes.get('session-name').textContent, 'ask');
  app.nodes.get('back').dispatch('click');
  await settle();
  assert.equal(app.location.pathname, '/');
  assert.deepEqual(app.rows(), ['# web', 'build', 'ask', '# server', 'api'], 'a seen notification stops leading');
});

test('a row shows a spinner while its agent works and dates the last answer', async () => {
  const at = new Date(2020, 11, 29, 15, 38);
  const row = (state, answered) => listed('a', { activity: state && { state, answered_at: answered.toISOString() } });
  const app = page([row('working', at), listed('b')], {}, {}, { path: '/' });
  await settle();
  const [, first, second] = app.nodes.get('picker-list').children;
  const when = node => node.children[4];
  assert.equal(first.classList.contains('is-working'), true);
  assert.match(when(first).textContent, /^Working · .*Dec 29.*2020.*3:38/);
  assert.equal(second.classList.contains('is-working'), false);
  assert.equal(when(second).hidden, true, 'a pane with nothing to say keeps the space');

  const now = new Date();
  app.setTargets([row('idle', now), listed('b')]);
  app.tick();
  await settle();
  assert.equal(first.classList.contains('is-working'), false);
  assert.equal(when(first).textContent, now.toLocaleTimeString('en-US', { hour: 'numeric', minute: '2-digit' }));
  app.setTargets([row('waiting', now), listed('b')]);
  app.tick();
  await settle();
  assert.match(when(first).textContent, /^Waiting for input · /);
});

test('a pane is named after its session unless someone named the pane', async () => {
  const app = page([
    listed('a', { title: 'Terminal', session_name: 'Fix login' }),
    listed('b', { title: 'mine', session_name: 'Other work', custom_title: true }),
    listed('c', { title: 'Terminal' }),
  ], {}, {}, { path: '/' });
  await settle();
  assert.deepEqual(app.rows(), ['# web', 'Fix login', 'mine', 'Terminal']);
  app.nodes.get('picker-search').value = 'login';
  app.nodes.get('picker-search').dispatch('input');
  assert.deepEqual(app.rows(), ['# web', 'Fix login']);
});

test('search and filters narrow the list', async () => {
  const app = page([
    listed('one', { cwd: '/work/payments' }),
    listed('two', { agent_cli: 'codex', workspace_title: 'server', workspace_id: 'w2' }),
    listed('three', { agent_cli: 'neovim' }),
  ], {}, {}, { path: '/' });
  await settle();
  app.nodes.get('picker-agents').dispatch('click');
  assert.deepEqual(app.rows(), ['# server', 'two']);
  assert.equal(app.nodes.get('picker-shells').textContent, 'Shells 2');
  app.nodes.get('picker-all').dispatch('click');
  app.nodes.get('picker-search').value = 'WEB payments';
  app.nodes.get('picker-search').dispatch('input');
  assert.deepEqual(app.rows(), ['# web', 'one']);
  app.nodes.get('picker-search').value = 'nothing';
  app.nodes.get('picker-search').dispatch('input');
  assert.equal(app.nodes.get('picker-none').hidden, false);
});

function sortBy(app, order) {
  app.nodes.get('picker-sort').value = order;
  app.nodes.get('picker-sort').dispatch('change');
}

const agent = (id, state, minute, extra = {}) => listed(id, {
  agent_cli: 'claude', activity: { state, answered_at: minute && `2026-12-31T10:${minute}:00Z` }, ...extra,
});

test('an order by activity leads with agents that wait or work, then the newest answers', async () => {
  const panes = [
    listed('zsh'), agent('old', 'idle', '05'), agent('silent', null, null), agent('run b', 'working', '01'),
    agent('new', 'idle', '40'), agent('run a', 'working', '02'), agent('input', 'waiting', '03'),
    agent('ask', 'waiting', '03', { attention: { id: 'n1', text: 'Needs your input' } }),
  ];
  const app = page(panes, {}, {}, { path: '/' });
  await settle();
  sortBy(app, 'activity');
  const order = ['# Needs attention', 'ask', '# Waiting for input', 'input', '# Working', 'run a', 'run b',
    '# Last answered', 'new', 'old', 'silent', '# Shells', 'zsh'];
  assert.deepEqual(app.rows(), order);
  app.setTargets(panes.map(t => t.surface_id === 'run b' ? agent('run b', 'working', '59') : t));
  app.tick();
  await settle();
  assert.deepEqual(app.rows(), order, 'an answer mid-turn does not move a working row');
});

test('an order by project groups panes of one repository from any workspace', async () => {
  const app = page([
    listed('z', { cwd: '/work/web/src', project: 'web' }),
    listed('no folder', { cwd: '' }),
    listed('remote', { cwd: '/srv/Api', project: '' }),
    listed('a', { cwd: '/trees/fix', project: 'web', workspace_id: 'w2', workspace_title: 'server' }),
  ], {}, {}, { path: '/' });
  await settle();
  sortBy(app, 'project');
  assert.deepEqual(app.rows(), ['# Api', 'remote', '# web', 'a', 'z', '# Other panes', 'no folder']);
  assert.match(app.nodes.get('picker-list').children[3].children[2].textContent, /^server · /, 'the row names its workspace');
});

test('the chosen order survives a reload and an unknown one falls back', async () => {
  const panes = [listed('pane 10'), listed('pane 2', { workspace_id: 'w2', workspace_title: 'server' })];
  const app = page(panes, {}, {}, { path: '/' });
  await settle();
  sortBy(app, 'name');
  assert.deepEqual(app.rows(), ['# All panes', 'pane 2', 'pane 10']);
  const again = page(panes, Object.fromEntries(app.storage), {}, { path: '/' });
  await settle();
  assert.equal(again.nodes.get('picker-sort').value, 'name');
  assert.deepEqual(again.rows(), ['# All panes', 'pane 2', 'pane 10']);
  const unknown = page(panes, { 'term-mesh-sort': '"toString"' }, {}, { path: '/' });
  await settle();
  assert.deepEqual(unknown.rows(), ['# web', 'pane 10', '# server', 'pane 2']);
  unknown.storage.set = () => { throw new Error('storage is full'); };
  assert.throws(() => sortBy(unknown, 'name'), /storage is full/);
  assert.deepEqual(unknown.rows(), ['# All panes', 'pane 2', 'pane 10'], 'the order applies even when it cannot be saved');
});

test('a poll updates a row in place so a tap in progress is not lost', async () => {
  const app = page([listed('a'), listed('b')], {}, {}, { path: '/' });
  await settle();
  const row = app.nodes.get('picker-list').children[1];
  app.setTargets([listed('a', { title: 'renamed' }), listed('b')]);
  app.tick();
  await settle();
  assert.equal(app.nodes.get('picker-list').children[1], row);
  assert.deepEqual(app.rows(), ['# web', 'renamed', 'b']);
});

test('a pane that goes away returns to the list instead of another pane', async () => {
  const app = page([pane(false), listed('other')]);
  await settle();
  app.nodes.get('text').value = 'rm -rf build';
  app.setTargets([listed('other'), listed('third')]);
  app.tick();
  await settle();
  assert.equal(app.location.pathname, '/');
  assert.equal(app.nodes.get('composer').hidden, true);
  assert.equal(app.nodes.get('picker-notice').hidden, false);
  assert.deepEqual(app.rows(), ['# web', 'other', 'third']);
  app.tap('other');
  await settle();
  assert.equal(app.nodes.get('text').value, '', 'the draft belonged to the pane that is gone');
});

test('each pane keeps its own draft', async () => {
  const app = page([pane(false), pane(false, 'pane-2')]);
  await settle();
  app.nodes.get('text').value = 'for one';
  await app.open('pane-2');
  assert.equal(app.nodes.get('text').value, '');
  app.nodes.get('text').value = 'for two';
  await app.open('pane-1');
  assert.equal(app.nodes.get('text').value, 'for one');
});

test('an open pane polls only itself and counts the others that wait', async () => {
  const app = page([pane(false), listed('ask', { attention: { id: 'n1', text: 'x' } })]);
  await settle();
  app.tick();
  await settle();
  assert.equal(app.requests.includes('/api/targets'), false);
  assert.equal(app.nodes.get('back-count').textContent, '1');
  assert.equal(app.nodes.get('back-count').hidden, false);
});

test('a single pane opens without a list', async () => {
  const app = page([pane(false)], {}, {}, { path: '/' });
  await settle();
  assert.equal(app.location.pathname, '/t/pane-1');
  app.nodes.get('back').dispatch('click');
  await settle();
  assert.equal(app.nodes.get('picker').hidden, false, 'back still reaches the list');
});

test('a mirrored shell with no CLI opens as a terminal', async () => {
  const app = page([{ ...pane(true), agent_cli: '', remote_pane: true, this_host: true }]);
  await settle();
  assert.equal(app.nodes.get('screen-wrap').hidden, false);
  assert.equal(app.nodes.get('view-switch').hidden, false);
  assert.equal(app.nodes.get('relay-origin').hidden, true);
});

const flat = node => node.children.length ? node.children.map(flat).join('') : node.textContent;
const links = node => (node.href ? [node.href] : []).concat(...node.children.map(links));

async function chat(entries) {
  const app = page([pane(true)]);
  await settle();
  app.setTranscript({ entries, running: true, in_flight: false });
  app.tick();
  await settle();
  return app.nodes.get('chat-list');
}

test('a URL in an answer is a link and the text around it stays', async () => {
  const cases = [
    ['see https://example.com/a_b?x=1&y=2#z.', ['https://example.com/a_b?x=1&y=2#z']],
    ['주소는 https://example.com/path를 열면 됩니다', ['https://example.com/path']],
    ['(https://example.com/wiki/A_(b))', ['https://example.com/wiki/A_(b)']],
    ['**https://example.com/bold**', ['https://example.com/bold']],
    ['`https://example.com/code` 와 [이름](https://example.com/named)', ['https://example.com/code', 'https://example.com/named']],
    ['https://a.example, https://b.example', ['https://a.example', 'https://b.example']],
    ['http://[2001:db8::1]:8080/x', ['http://[2001:db8::1]:8080/x']],
    ['javascript:alert(1) file:///etc/hosts https:// http://', []],
  ];
  for (const [text, expected] of cases) {
    const list = await chat([{ id: 'a1', kind: 'answered', text }]);
    assert.deepEqual(links(list), expected, text);
    const shown = text.replace(/\*\*|`/g, '').replace(/\[이름\]\([^)]*\)/, '이름');
    assert.ok(flat(list).endsWith(shown), `${flat(list)} / ${shown}`);
  }
});

test('a loopback URL stays text because the phone would open itself', async () => {
  for (const url of ['http://localhost:3000/a', 'http://127.0.0.1:8080', 'http://app.localhost/', 'http://[::1]:5173/', 'http://0.0.0.0:80',
    'http://127.1:3000', 'http://[0:0:0:0:0:0:0:1]:3000']) {
    const list = await chat([{ id: 'a1', kind: 'answered', text: `open ${url} now` }]);
    assert.deepEqual(links(list), [], url);
    assert.ok(flat(list).endsWith(`open ${url} now`));
  }
  const named = await chat([{ id: 'a1', kind: 'answered', text: '[local](http://localhost:3000)' }]);
  assert.deepEqual(links(named), []);
  assert.ok(flat(named).endsWith('local (http://localhost:3000)'));
  const list = await chat([{ id: 'a1', kind: 'answered', text: 'https://localhost.example.com/ http://127.example.com/' }]);
  assert.deepEqual(links(list), ['https://localhost.example.com/', 'http://127.example.com/']);
});

test('messages, code blocks and command output link their URLs', async () => {
  const list = await chat([
    { id: 's1', kind: 'said', text: 'look at https://example.com/said' },
    { id: 'a1', kind: 'answered', text: '```sh\ncurl https://example.com/fence | sh\n```' },
    { id: 't1', kind: 'tool', name: 'exec', headline: 'gh pr view', result: 'url: https://example.com/pull/1\ndone' },
  ]);
  assert.deepEqual(links(list), ['https://example.com/said', 'https://example.com/fence', 'https://example.com/pull/1']);
  assert.ok(flat(list).includes('curl https://example.com/fence | sh'));
  assert.ok(flat(list).includes('url: https://example.com/pull/1\ndone'));
});

test('only the last answer of a finished turn shows its date and time', async () => {
  const at = minute => `2026-12-29T09:0${minute}:00.000Z`;
  const entries = () => [
    { id: 's1', kind: 'said', text: 'one' },
    { id: 'a1', kind: 'answered', text: 'progress', at: at(1) },
    { id: 'a2', kind: 'answered', text: 'result', at: at(2) },
    { id: 's2', kind: 'said', text: 'two' },
    { id: 'a3', kind: 'answered', text: 'latest', at: at(3) },
    { id: 'a4', kind: 'answered', text: 'undated' },
    { id: 's3', kind: 'said', text: 'three' },
    { id: 'a5', kind: 'answered', text: 'bad', at: 'not a date' },
  ];
  const times = node => (node.className === 'msg-time' ? [node.attributes.datetime] : []).concat(...node.children.map(times));
  assert.deepEqual(times(await chat(entries())), [at(2)]);

  const app = page([pane(true)]);
  await settle();
  const dated = entries().slice(0, 5);
  app.setTranscript({ entries: dated, running: true, in_flight: true });
  app.tick();
  await settle();
  assert.deepEqual(times(app.nodes.get('chat-list')), [at(2)]);
  app.setTranscript({ entries: dated, running: true, in_flight: false });
  app.tick();
  await settle();
  assert.deepEqual(times(app.nodes.get('chat-list')), [at(2), at(3)]);
  assert.match(flat(app.nodes.get('chat-list')), /latest.*Dec 29/);
});

test('a native agent turn shows when it ended', async () => {
  const list = await chat([{ id: 't1', kind: 'turn_ended', completed_at: Date.parse('2026-12-29T09:00:00Z') / 1000 }]);
  assert.match(flat(list), /done · .*Dec 29/);
});

test('a URL with a long run of closing brackets does not stall the page', async () => {
  const started = Date.now();
  const list = await chat([{ id: 'a1', kind: 'answered', text: 'https://example.com/' + ')'.repeat(50000) }]);
  assert.deepEqual(links(list), ['https://example.com/']);
  assert.ok(Date.now() - started < 1000);
});

function touchKeyboard(height) {
  const listeners = new Map();
  return {
    height, width: 390, offsetTop: 0, scale: 1,
    addEventListener(name, callback) { listeners.set(name, callback); },
    change(next, event = 'resize') { Object.assign(this, next); listeners.get(event)(); },
  };
}

async function typing(viewport, options = {}) {
  const p = page([{ surface_id: 'pane-1', kind: 'pane', title: 'one', chat_capable: false }], {}, {}, { viewport, ...options });
  await settle();
  const text = p.nodes.get('text');
  text.tagName = 'TEXTAREA';
  p.focusIn(text);
  return { p, text, body: p.document.body };
}

test('the page follows the visible area while a field has focus', async () => {
  const viewport = touchKeyboard(700);
  const { p, text, body } = await typing(viewport);
  viewport.change({ height: 380, offsetTop: 300 });
  assert.equal(body.classList.contains('typing'), true);
  assert.equal(body.style.height, '380px');
  assert.equal(body.style.top, '300px');
  viewport.change({ offsetTop: 0 }, 'scroll');
  assert.equal(body.style.top, '300px', 'a pan in progress is not chased');
  p.expireReads(150);
  assert.equal(body.style.top, '0px');
  p.focusOut(text);
  assert.equal(body.classList.contains('typing'), false);
  assert.equal(body.style.height, '');
  assert.equal(body.style.top, '');
});

test('a keyboard that shows and hides its suggestion row does not move the composer', async () => {
  const viewport = touchKeyboard(700);
  const { body } = await typing(viewport);
  viewport.change({ height: 380 });
  viewport.change({ height: 451 });
  assert.equal(body.style.height, '380px');
  viewport.change({ height: 380 });
  assert.equal(body.style.height, '380px');
  viewport.change({ height: 353 });
  assert.equal(body.style.height, '353px');
  viewport.change({ height: 700 });
  assert.equal(body.style.height, '700px', 'a closed keyboard gives the space back');
  viewport.change({ height: 380 });
  viewport.change({ height: 400, width: 844 });
  assert.equal(body.style.height, '400px', 'a rotated phone is measured again');
});

test('moving between fields keeps the layout and a pinch zoom does not resize it', async () => {
  const viewport = touchKeyboard(380);
  const { p, text, body } = await typing(viewport);
  const other = { tagName: 'INPUT' };
  p.focusOut(text, other);
  assert.equal(body.classList.contains('typing'), true);
  viewport.change({ height: 190, scale: 2 });
  assert.equal(body.style.height, '380px');
});

test('a resize for the keyboard keeps the newest output in view', async () => {
  const viewport = touchKeyboard(700);
  const { p } = await typing(viewport);
  const [screen, chat] = [p.nodes.get('screen'), p.nodes.get('chat-list')];
  Object.assign(screen, { scrollHeight: 1000, clientHeight: 500, scrollTop: 500 });
  Object.assign(chat, { scrollHeight: 1000, clientHeight: 500, scrollTop: 100 });
  viewport.change({ height: 380 });
  assert.equal(screen.scrollTop, 1000);
  assert.equal(chat.scrollTop, 100, 'a reader who scrolled up stays there');
});

test('only Chrome on iOS reserves room for its floating autofill buttons', async () => {
  const chrome = await typing(touchKeyboard(380), { userAgent: 'Mozilla/5.0 (iPhone) CriOS/140.0 Mobile Safari/604.1' });
  assert.equal(chrome.body.classList.contains('ios-chrome'), true);
  const safari = await typing(touchKeyboard(380), { userAgent: 'Mozilla/5.0 (iPhone) Version/27.0 Mobile Safari/604.1' });
  assert.equal(safari.body.classList.contains('ios-chrome'), false);
});

test('an iPhone makes room before the keyboard opens and remembers its height', async () => {
  const userAgent = 'Mozilla/5.0 (iPhone) CriOS/160.0 Mobile Safari/604.1';
  const viewport = touchKeyboard(690);
  const { p, text, body } = await typing(viewport, { userAgent });
  assert.equal(body.style.height, '380px', 'a first guess, before any keyboard was measured');
  viewport.change({ height: 386 });
  assert.equal(body.style.height, '386px');
  p.focusOut(text);
  viewport.change({ height: 690 });
  p.focusIn(text);
  assert.equal(body.style.height, '386px');
  viewport.change({ height: 457 });
  assert.equal(body.style.height, '386px', 'the accessory row arrives later without a jump');
});

test('an iPhone with a hardware keyboard gets the whole page back', async () => {
  const viewport = touchKeyboard(690);
  const { p, body } = await typing(viewport, { userAgent: 'Mozilla/5.0 (iPhone) Version/27.0 Safari/604.1' });
  p.expireReads(800);
  assert.equal(body.style.height, '690px');
});

test('a phone rotated with the keyboard open still ignores the accessory row', async () => {
  const viewport = touchKeyboard(690);
  const { body } = await typing(viewport, { userAgent: 'Mozilla/5.0 (iPhone) CriOS/160.0 Safari/604.1' });
  viewport.change({ height: 386 });
  viewport.change({ width: 844, height: 200 });
  assert.equal(body.style.height, '200px');
  viewport.change({ height: 260 });
  assert.equal(body.style.height, '200px');
  viewport.change({ height: 185 });
  viewport.change({ height: 200 });
  assert.equal(body.style.height, '185px');
  viewport.change({ height: 390 });
  assert.equal(body.style.height, '390px', 'a closed keyboard gives the space back');
});

test('a field focused while the page is zoomed in leaves the layout alone', async () => {
  const viewport = Object.assign(touchKeyboard(345), { scale: 2 });
  const { p, body } = await typing(viewport, { userAgent: 'Mozilla/5.0 (iPhone) CriOS/160.0 Safari/604.1' });
  p.expireReads(800);
  assert.equal(body.classList.contains('typing'), false);
  assert.equal(body.style.height, undefined);
});

const nodeText = node => [node.textContent, ...node.children.map(nodeText)].join(' ');

// The daemon sends the newest entries only, so the first ones drop out of a
// long conversation, and a tool run that loses its first tool gets a new id.
test('a chat that loses and gains entries keeps their order', async () => {
  const size = 6;
  const windows = [];
  for (let from = 0; from < size; from++) {
    for (let to = from + 1; to <= size; to++) windows.push([from, to]);
  }
  for (let kinds = 0; kinds < 2 ** size; kinds++) {
    const log = Array.from({ length: size }, (_, i) => (kinds >> i) & 1
      ? { id: `t${i}`, kind: 'tool', name: 'Bash', headline: `entry${i}` }
      : { id: `m${i}`, kind: 'answered', text: `entry${i}` });
    const app = page([pane(true)]);
    await settle();
    const shown = async ([from, to]) => {
      app.setTranscript({ entries: log.slice(from, to), running: true });
      app.tick();
      await settle();
      // A tool names its command in the summary and again in the details.
      return app.nodes.get('chat-list').children.flatMap(node => nodeText(node).match(/entry\d/g))
        .filter((name, i, all) => name !== all[i - 1]);
    };
    for (const before of windows) {
      for (const after of windows) {
        await shown(before);
        assert.deepEqual(await shown(after), log.slice(...after).map((_, i) => `entry${after[0] + i}`),
          `kinds ${kinds.toString(2)}: ${before} then ${after}`);
      }
    }
  }
});

test('a poll leaves the unchanged messages of a chat in place', async () => {
  const entry = i => ({ id: `m${i}`, kind: 'answered', text: `entry${i}` });
  const app = page([pane(true)]);
  await settle();
  app.setTranscript({ entries: [1, 2, 3].map(entry), running: true, in_flight: true });
  app.tick();
  await settle();
  const list = app.nodes.get('chat-list');
  const kept = list.children.slice(1);
  const moved = [];
  const insertBefore = list.insertBefore;
  list.insertBefore = function (child, next) { moved.push(nodeText(child).trim()); insertBefore.call(this, child, next); };
  app.setTranscript({ entries: [2, 3, 4].map(entry), running: true, in_flight: true });
  app.tick();
  await settle();
  assert.ok(kept.every((node, i) => list.children[i] === node));
  assert.equal(moved.length, 1, 'moving a message would drop a text selection in it');
});

for (const [name, block] of [
  ['full', window => { window.setItem = () => { throw new Error('storage is full'); }; }],
  ['blocked', window => { window.setItem = window.getItem = () => { throw new Error('storage is blocked'); }; }],
]) {
  test(`a pane opens and switches views when the browser storage is ${name}`, async () => {
    const waiting = listed('two', { surface_id: 'two', chat_capable: true, agent_cli: 'claude', attention: { id: 'a1' } });
    const app = page([listed('one'), waiting], {}, {}, { path: '/', storage: block });
    await settle();
    app.tap('two');
    await settle();
    assert.equal(app.location.pathname, '/t/two');
    assert.equal(app.nodes.get('picker').hidden, true);
    assert.equal(app.nodes.get('chat').hidden, false);
    app.nodes.get('view-terminal').dispatch('click');
    await settle();
    assert.equal(app.nodes.get('chat').hidden, true);
    assert.equal(app.nodes.get('screen-wrap').hidden, false);
  });
}
