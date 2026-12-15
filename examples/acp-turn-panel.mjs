// A client owns the authenticated ACP transport; never put credentials or a
// local HTTP listener in a web view. Re-mount on session changes.
export function mountTurnPanel(host, {sessionId, request, notify}) {
  const doc = host.ownerDocument;
  const status = doc.createElement('output');
  status.setAttribute('aria-live', 'polite');
  const actions = doc.createElement('div');
  const details = doc.createElement('ol');
  const view = doc.createElement('section');
  view.setAttribute('aria-label', 'Turn controls');
  view.append(status, actions, details);
  host.replaceChildren(view);
  let revision = 0;
  let closed = false;
  let timer;
  let state;

  function button(label, fn) {
    const control = doc.createElement('button');
    control.type = 'button';
    control.textContent = label;
    control.addEventListener('click', fn);
    actions.append(control);
    return control;
  }
  const toggle = button('Pause', () => refresh(state.pauseRequested ? 'resume' : 'pause'));
  const cancel = button('Cancel turn', async () => {
    cancel.disabled = true;
    try {
      await notify('session/cancel', {sessionId});
      await refresh();
    } catch { if (!closed) status.textContent = 'Cancellation not confirmed. Inspect the live state.'; }
  });
  button('Inspect', () => refresh());
  toggle.disabled = cancel.disabled = true;

  async function refresh(action = 'checkpoint') {
    if (closed) return;
    const ticket = ++revision;
    clearTimeout(timer);
    toggle.disabled = true;
    try {
      const current = await request(`graff/${action}`, {sessionId});
      if (closed || ticket !== revision) return;
      state = current;
      status.textContent = `${state.state} · turn ${state.turn} · boundary ${state.boundary} · ${state.pauses} pauses`;
      toggle.textContent = state.paused ? 'Resume' : state.pauseRequested ? 'Withdraw pause' : 'Pause';
      cancel.disabled = toggle.disabled = !state.active || state.cancelled;
      if (state.pauseRequested && !state.paused) timer = setTimeout(refresh, 350);
    } catch {
      if (!closed && ticket === revision) status.textContent = 'Live state unavailable. Inspect to retry.';
    }
  }

  function showReport(report) {
    if (closed || report.v !== 1 || !Array.isArray(report.operations)) return;
    details.replaceChildren();
    // Never interpret a handoff as markup, commands or source for control RPCs.
    for (const op of report.operations.filter(op => op.next !== 'complete').slice(-100)) {
      const li = doc.createElement('li');
      li.textContent = `Worker ${op.worker} · ${op.kind} · ${op.phase} · ${op.next}`;
      details.append(li);
    }
  }
  return {refresh: () => refresh(), showReport, close() {
    closed = true;
    clearTimeout(timer);
    view.remove();
  }};
}
