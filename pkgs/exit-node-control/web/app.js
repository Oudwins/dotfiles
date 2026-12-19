const byId = (id) => document.getElementById(id);
const feedback = byId('feedback');
const list = byId('nodes');
let busy = false;

async function request(path, options = {}) {
  const response = await fetch(path, { ...options, signal: AbortSignal.timeout(30000) });
  const result = await response.json();
  if (!response.ok) throw new Error(result.error || 'The service could not complete this request.');
  return result;
}

function setSelected(button, selected) {
  button.setAttribute('aria-pressed', selected);
  const action = button.querySelector('.action');
  if (button.disabled) action.textContent = 'Offline';
  else if (selected) action.textContent = '✓ Active';
  else action.textContent = button.value ? 'Use' : 'Go direct';
}

function render({ current, nodes }) {
  byId('label').textContent = 'Hermes web route';
  byId('current').textContent = current?.name ?? 'Direct';

  const focused = list.contains(document.activeElement) ? document.activeElement.value : undefined;
  const direct = { name: '', os: 'From this server', online: true };
  list.replaceChildren(...[direct, ...nodes].map(({ name, os, online }) => {
    const button = byId('choice').content.firstElementChild.cloneNode(true);
    button.value = name;
    button.disabled = !online;
    setSelected(button, name === (current?.name ?? ''));
    button.querySelector('b').textContent = name || 'Direct';
    button.querySelector('small').textContent = os;
    button.addEventListener('click', () => {
      if (button.getAttribute('aria-pressed') === 'false') update(name);
    });
    return button;
  }));
  if (focused !== undefined) {
    const target = Array.from(list.children).find(button => button.value === focused && !button.disabled);
    (target ?? byId('refresh')).focus({ preventScroll: true });
  }
}

async function update(node, silent = false) {
  if (busy) return;
  busy = true;
  const switching = node !== undefined;
  if (!silent) {
    feedback.textContent = '';
    byId('label').textContent = switching ? 'Switching route…' : 'Checking exit nodes…';
  }
  try {
    const result = switching
      ? await request('/api/exit-node', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ node }) })
      : await request('/api/state');
    render(result);
    feedback.textContent = '';
  } catch (error) {
    byId('label').textContent = list.childElementCount ? 'Last known route' : 'Hermes route';
    if (!list.childElementCount) byId('current').textContent = 'Unknown';
    const previous = list.querySelector('[aria-pressed="true"]:enabled');
    if (previous) setSelected(previous, false);
    const reason = error instanceof TypeError ? 'Server unreachable.' : error.message.replace(/[.]$/, '') + '.';
    feedback.textContent = `${switching ? 'Couldn’t switch' : 'Couldn’t refresh'}. ${reason} Try refreshing.`;
  } finally {
    busy = false;
  }
}

byId('refresh').addEventListener('click', () => update());
update();
setInterval(() => { if (!document.hidden) update(undefined, true); }, 60000);
