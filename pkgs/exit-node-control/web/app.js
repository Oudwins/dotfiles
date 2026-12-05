const byId = (id) => document.getElementById(id);
let busy = false;

async function request(path, options = {}) {
  const response = await fetch(path, { ...options, signal: AbortSignal.timeout(30000) });
  const result = await response.json();
  if (!response.ok) throw new Error(result.error || 'The service could not complete this request.');
  return result;
}

function render({ current, fallback, nodes }) {
  byId('current').dataset.state = current ? 'on' : 'off';
  byId('status').textContent = current ? `Exiting via ${current.name}.` : 'Direct from this server.';
  byId('nodes').replaceChildren(...nodes.map((node) => {
    const row = document.createElement('div');
    const name = document.createElement('dt');
    const use = document.createElement('dd');
    const button = document.createElement('button');
    name.textContent = node.name;
    button.className = 'refresh';
    button.type = 'button';
    button.disabled = !node.online || node.name === current?.name;
    button.textContent = node.name === current?.name ? 'In use' : node.online ? 'Use' : 'Offline';
    button.addEventListener('click', () => update(node.name));
    use.append(`${[node.os, node.location].filter(Boolean).join(' · ')} `, button);
    row.append(name, use);
    return row;
  }));
  byId('direct').disabled = !current;
  if (fallback) {
    byId('feedback').textContent = `${fallback.from} went offline at ${new Date(fallback.at).toLocaleTimeString()}; switched to direct.`;
  }
}

async function update(node) {
  if (busy) return;
  busy = true;
  byId('feedback').classList.remove('error');
  byId('feedback').textContent = node === undefined ? 'Reading exit nodes…' : `Switching to ${node || 'direct'}…`;
  try {
    const result = node === undefined ? await request('/api/state')
      : await request('/api/exit-node', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ node }) });
    byId('feedback').textContent = node === undefined ? 'Exit nodes confirmed.' : 'Switched.';
    render(result);
  } catch (error) {
    byId('current').dataset.state = 'unknown';
    byId('feedback').textContent = error.message;
    byId('feedback').classList.add('error');
  } finally {
    busy = false;
  }
}

byId('refresh').addEventListener('click', () => update());
byId('direct').addEventListener('click', () => update(''));
update();
setInterval(() => { if (!document.hidden) update(); }, 60000);
