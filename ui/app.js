(() => {
  'use strict';
  const $ = id => document.getElementById(id);
  const params = new URLSearchParams(location.search);
  const token = params.get('t') || sessionStorage.getItem('t') || '';
  try { sessionStorage.setItem('t', token); } catch (e) {}
  history.replaceState(null, '', location.pathname);   // keep the token out of the address bar / history

  let uags = [];            // [{file,name,target}]
  const selected = new Set();
  let active = false;
  let hasDefaultPassword = false;

  async function api(method, path, body) {
    const res = await fetch(path, {
      method, headers: { 'X-Token': token, 'Content-Type': 'application/json' },
      body: body ? JSON.stringify(body) : undefined
    });
    const data = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(data.error || res.statusText);
    return data;
  }
  function showError(msg) {
    const e = $('error'); e.textContent = msg || ''; e.hidden = !msg;
    if (msg) setTimeout(() => { if (e.textContent === msg) e.hidden = true; }, 12000);
  }
  const guard = fn => async (...a) => { try { showError(''); await fn(...a); } catch (err) { showError(err.message); } };

  function el(tag, props = {}, ...kids) {
    const n = document.createElement(tag);
    Object.assign(n, props);
    kids.forEach(k => n.append(k));
    return n;
  }

  /* ---------- appliance list ---------- */
  function renderList() {
    const q = $('filter').value.trim().toLowerCase();
    const ul = $('uaglist'); ul.replaceChildren();
    const shown = uags.filter(u => !q || (u.file + ' ' + u.name + ' ' + u.target).toLowerCase().includes(q));
    shown.forEach(u => {
      const cb = el('input', { type: 'checkbox', checked: selected.has(u.file), disabled: active });
      cb.addEventListener('change', () => { cb.checked ? selected.add(u.file) : selected.delete(u.file); updateCount(); });
      const text = el('span', {}, u.file);
      const meta = [u.name && u.name !== u.file.replace(/\.ini$/i, '') ? 'VM: ' + u.name : '', u.target ? 'Target: ' + u.target : '']
        .filter(Boolean).join('  ·  ');
      if (meta) text.append(el('span', { className: 'meta' }, meta));
      ul.append(el('li', {}, el('label', {}, cb, text)));
    });
    $('empty').hidden = uags.length > 0;
    updateCount();
  }
  function updateCount() { $('count').textContent = selected.size + ' selected'; }

  async function loadUags() {
    const folder = $('inifolder').value.trim();
    if (!folder) { uags = []; selected.clear(); renderList(); return; }
    const d = await api('GET', '/api/uags?folder=' + encodeURIComponent(folder));
    uags = d.uags; selected.clear(); renderList();
  }

  /* ---------- options ---------- */
  function syncCreds() {
    $('creds').hidden = !$('updatetarget').checked;
    $('passhint').textContent = hasDefaultPassword ? 'Leave the password blank to use the default configured in settings.ini.' : '';
  }

  /* ---------- status polling ---------- */
  function renderState(s) {
    active = s.active;
    const tb = $('jobs');
    if (s.jobs.length) {
      tb.replaceChildren(...s.jobs.map(j => el('tr', {},
        el('td', {}, j.name),
        el('td', {}, el('span', { className: 'chip ' + j.status }, j.status)),
        el('td', {}, j.started), el('td', {}, j.ended),
        el('td', {}, j.note, ...(j.status === 'Running' || j.status === 'Finished'
          ? [' ', el('button', { className: 'btn small ghost', onclick: () => openLog(j.name) }, 'View log')] : [])))));
    }
    const log = $('log'), atBottom = log.scrollTop + log.clientHeight >= log.scrollHeight - 20;
    log.textContent = s.log.join('\n');
    if (atBottom) log.scrollTop = log.scrollHeight;
    $('deploy').disabled = active;
    $('stop').hidden = !(active && s.jobs.some(j => j.status === 'Queued'));
    ['inifolder', 'ova', 'browse-folder', 'browse-ova', 'reload', 'updatetarget', 'demo', 'vcuser', 'vcpass']
      .forEach(id => $(id).disabled = active);
    document.querySelectorAll('#uaglist input').forEach(i => i.disabled = active);
  }
  async function poll() {
    try { renderState(await api('GET', '/api/state')); }
    catch (e) { showError('Lost connection to the local server. Was it stopped?'); }
    setTimeout(poll, active ? 1000 : 3000);
  }

  /* ---------- per-appliance log viewer ---------- */
  let logName = null, logTimer = null;
  async function refreshLog() {
    if (!logName) return;
    try {
      const d = await api('GET', '/api/joblog?name=' + encodeURIComponent(logName));
      const pre = $('l-text'), atBottom = pre.scrollTop + pre.clientHeight >= pre.scrollHeight - 20;
      pre.textContent = d.text || '(no output yet)';
      $('l-file').textContent = d.file ? 'File: ' + d.file : '';
      if (atBottom) pre.scrollTop = pre.scrollHeight;
    } catch (e) { $('l-text').textContent = e.message; }
    logTimer = setTimeout(refreshLog, 2000);
  }
  function openLog(name) {
    logName = name; $('l-title').textContent = name; $('l-text').textContent = 'Loading...';
    $('logdlg').showModal(); clearTimeout(logTimer); refreshLog();
  }
  $('l-close').onclick = () => $('logdlg').close();
  $('logdlg').addEventListener('close', () => { logName = null; clearTimeout(logTimer); });

  /* ---------- deploy flow ---------- */
  function confirmRun() {
    const demo = $('demo').checked, list = [...selected];
    const body = $('c-body'); body.replaceChildren();
    body.append(
      el('p', {}, `${demo ? 'Dry run for' : 'Deploy'} ${list.length} appliance${list.length === 1 ? '' : 's'} using:`),
      el('p', {}, el('code', {}, $('ova').value.trim())),
      el('ul', {}, ...list.map(f => el('li', {}, f))));
    if ($('updatetarget').checked)
      body.append(el('p', {}, 'Target credentials will be rewritten for vCenter user ', el('code', {}, $('vcuser').value || '(default)'), '.'));
    if (!demo)
      body.append(el('p', { className: 'danger' }, 'This starts real deployments. Each one opens its own PowerShell window and creates a VM in vCenter.'));
    $('c-title').textContent = demo ? 'Confirm dry run' : 'Confirm deployment';
    $('c-ok').textContent = demo ? 'Run dry run' : `Deploy ${list.length}`;
    $('confirm').showModal();
  }

  /* ---------- wire up ---------- */
  $('browse-folder').onclick = guard(async () => {
    const d = await api('POST', '/api/browse', { kind: 'folder', initial: $('inifolder').value });
    if (d.path) { $('inifolder').value = d.path; await loadUags(); }
  });
  $('browse-ova').onclick = guard(async () => {
    // Field holds either a folder (the settings.ini default) or an .ova file path; open the dialog in the folder
    const v = $('ova').value.trim();
    const d = await api('POST', '/api/browse', { kind: 'file', initial: /\.ova$/i.test(v) ? v.replace(/[^\\\/]*$/, '') : v });
    if (d.path) $('ova').value = d.path;
  });
  $('reload').onclick = guard(loadUags);
  $('inifolder').addEventListener('change', guard(loadUags));
  $('filter').addEventListener('input', renderList);
  $('sel-all').onclick = () => { uags.forEach(u => selected.add(u.file)); renderList(); };
  $('sel-none').onclick = () => { selected.clear(); renderList(); };
  $('updatetarget').addEventListener('change', syncCreds);

  $('deploy').onclick = guard(async () => {
    if (!$('inifolder').value.trim()) throw new Error('Choose an INI directory.');
    if (!/\.ova$/i.test($('ova').value.trim())) throw new Error('Choose an OVA image: the field holds a folder or a non-.ova path. Use Browse to pick the file.');
    if (!selected.size) throw new Error('Select at least one appliance.');
    confirmRun();
  });
  $('confirm').addEventListener('close', guard(async () => {
    if ($('confirm').returnValue !== 'ok') return;
    await api('POST', '/api/deploy', {
      folder: $('inifolder').value.trim(), ova: $('ova').value.trim(), uags: [...selected],
      updateTarget: $('updatetarget').checked, demo: $('demo').checked,
      user: $('vcuser').value.trim(), pass: $('vcpass').value
    });
    $('vcpass').value = '';          // do not keep the password in the page
    renderState(await api('GET', '/api/state'));
  }));
  $('stop').onclick = guard(() => api('POST', '/api/stop'));
  $('quit').onclick = guard(async () => {
    if (!confirm('Stop the local web server? Deployments already running keep going in their own windows.')) return;
    await api('POST', '/api/quit');
    document.body.replaceChildren(el('p', { style: 'padding:40px' }, 'Server stopped. You can close this tab.'));
  });

  /* ---------- config (defaults from settings.ini) ---------- */
  let lastConfig = null;
  // Applies config to the page. Only fields whose default changed since `prev` are overwritten,
  // so a settings edit never clobbers what the user has already picked on the form.
  // Returns true when the INI directory default changed (caller reloads the list).
  function applyConfig(c, prev) {
    const changed = k => !prev || prev[k] !== c[k];
    $('maxjobs').textContent = c.maxJobs;
    $('runtimefolder').textContent = c.runtimeFolder;
    if (changed('iniFolder')) $('inifolder').value = c.iniFolder;
    // The OVA field starts at ovafolder from settings.ini; a file the user has already picked is left alone
    const ova = $('ova').value.trim();
    if (changed('ovaFolder') && (!ova || (prev && ova === prev.ovaFolder))) $('ova').value = c.ovaFolder || '';
    if (changed('updateTarget')) $('updatetarget').checked = c.updateTarget;
    if (changed('demo')) $('demo').checked = c.demo;
    if (changed('user')) $('vcuser').value = c.user || '';
    hasDefaultPassword = c.hasDefaultPassword;
    const p = $('problems'); p.textContent = c.problems.join(' '); p.hidden = c.problems.length === 0;
    syncCreds();
    lastConfig = c;
    return changed('iniFolder');
  }

  /* ---------- settings.ini editor ---------- */
  const FOLDER_KEYS = new Set(['inifolder', 'runtimefolder', 'ovafolder']);
  const FILE_KEYS = new Set(['uagdeployscript']);
  const YESNO_KEYS = new Set(['updatetarget', 'demo']);
  const PSBOOL_KEYS = new Set(['disableverification', 'nosslverify']);
  const NUMBER_KEYS = { maxjobs: 1, deploymentpausetime: 0, checktime: 0 };   // key -> minimum

  let sModel = null;
  const pendingChanges = new Map();            // "section\0key" -> {section,key,value}
  const pkey = (s, k) => s + '\u0000' + k;

  function setStatus(text, cls) { const m = $('s-msg'); m.textContent = text || ''; m.className = 'smsg ' + (cls || ''); }
  function updateSettingsFooter() {
    const n = pendingChanges.size;
    $('s-save').disabled = n === 0 || sModel.locked;
    $('s-discard').disabled = n === 0;
    if (n) setStatus(`${n} unsaved change${n === 1 ? '' : 's'}`);
    else if (!$('s-msg').classList.contains('ok')) setStatus('');
  }

  function plainRow(sec, e, wrap) {
    const id = `set-${sec}-${e.key}`, k = e.key.toLowerCase();
    let ctl;
    if (YESNO_KEYS.has(k) || PSBOOL_KEYS.has(k)) {
      const opts = YESNO_KEYS.has(k) ? ['Yes', 'No'] : ['$True', '$False'];
      if (!opts.includes(e.value)) opts.unshift(e.value);
      ctl = el('select', { id }, ...opts.map(o => el('option', { value: o, selected: o === e.value }, o === '' ? '(empty)' : o)));
    } else if (k in NUMBER_KEYS) {
      ctl = el('input', { id, type: 'number', min: NUMBER_KEYS[k], step: 1, value: e.value });
    } else {
      ctl = el('input', { id, type: 'text', spellcheck: false, value: e.value });
    }
    ctl.disabled = sModel.locked;
    const onChange = () => {
      if (ctl.value === e.value) pendingChanges.delete(pkey(sec, e.key));
      else pendingChanges.set(pkey(sec, e.key), { section: sec, key: e.key, value: ctl.value });
      wrap.classList.toggle('dirty', pendingChanges.has(pkey(sec, e.key)));
      setStatus(''); updateSettingsFooter();
    };
    ctl.addEventListener('input', onChange); ctl.addEventListener('change', onChange);

    const line = el('div', { className: 'row' }, ctl);
    if (FOLDER_KEYS.has(k) || FILE_KEYS.has(k)) {
      const b = el('button', { type: 'button', className: 'btn', disabled: sModel.locked, onclick: guardSettings(async () => {
        const d = await api('POST', '/api/browse', { kind: FOLDER_KEYS.has(k) ? 'folder' : 'script', initial: ctl.value });
        if (d.path) { ctl.value = d.path; onChange(); }
      }) }, 'Browse');
      line.append(b);
    }
    return line;
  }

  // Secret values are never sent to the browser: show state only, and let the user replace or clear.
  function secretRow(sec, e, wrap) {
    const key = pkey(sec, e.key);
    let editing = false;
    const status = el('span', { className: 'sstate' });
    const input = el('input', { type: 'password', autocomplete: 'new-password', placeholder: 'New value', hidden: true, id: `set-${sec}-${e.key}` });
    const change = el('button', { type: 'button', className: 'btn small', disabled: sModel.locked }, 'Change');
    const clear = el('button', { type: 'button', className: 'btn small ghost', disabled: sModel.locked, hidden: !e.hasValue }, 'Clear');
    const undo = el('button', { type: 'button', className: 'btn small ghost', hidden: true }, 'Undo');
    function refresh() {
      const p = pendingChanges.get(key);
      status.textContent = p ? (p.value === '' ? 'Will be cleared' : 'New value entered')
        : e.isPlaceholder ? 'Placeholder (you are prompted at run time)' : e.hasValue ? 'Set' : 'Not set';
      input.hidden = !editing;
      change.hidden = editing || !!p; clear.hidden = !e.hasValue || editing || !!p;
      undo.hidden = !(editing || p);
      wrap.classList.toggle('dirty', !!p);
      setStatus(''); updateSettingsFooter();
    }
    change.onclick = () => { editing = true; input.value = ''; refresh(); input.focus(); };
    clear.onclick = () => { pendingChanges.set(key, { section: sec, key: e.key, value: '' }); refresh(); };
    undo.onclick = () => { editing = false; input.value = ''; pendingChanges.delete(key); refresh(); };
    input.addEventListener('input', () => {
      if (input.value === '') pendingChanges.delete(key);
      else pendingChanges.set(key, { section: sec, key: e.key, value: input.value });
      refresh();
    });
    refresh();
    return el('div', { className: 'row' }, status, change, clear, input, undo);
  }

  function renderSettings() {
    const body = $('s-body'); body.replaceChildren();
    sModel.sections.forEach(s => {
      body.append(el('h4', {}, s.name));
      s.entries.forEach(e => {
        const wrap = el('div', { className: 'srow' });
        wrap.append(el('label', { htmlFor: `set-${s.name}-${e.key}` }, e.key));
        wrap.append(e.secret ? secretRow(s.name, e, wrap) : plainRow(s.name, e, wrap));
        if (e.comment) wrap.append(el('p', { className: 'hint' }, e.comment));
        body.append(wrap);
      });
    });
    $('s-file').textContent = sModel.file;
    $('s-lock').hidden = !sModel.locked;
    updateSettingsFooter();
  }

  const guardSettings = fn => async (...a) => { try { await fn(...a); } catch (err) { setStatus(err.message, 'err'); } };

  async function openSettings() {
    pendingChanges.clear(); setStatus('');
    sModel = await api('GET', '/api/settings');
    renderSettings();
    $('settingsdlg').showModal();
  }
  function closeSettings() {
    if (pendingChanges.size && !confirm('Discard your unsaved changes to settings.ini?')) return;
    pendingChanges.clear(); $('settingsdlg').close();
  }

  $('open-settings').onclick = guard(openSettings);
  $('s-close').onclick = closeSettings;
  $('settingsdlg').addEventListener('cancel', e => { e.preventDefault(); closeSettings(); });   // Esc
  $('s-discard').onclick = () => { pendingChanges.clear(); renderSettings(); setStatus(''); };
  $('s-save').onclick = guardSettings(async () => {
    const changes = [...pendingChanges.values()];
    if (!changes.length) return;
    if (!confirm(`Save ${changes.length} change${changes.length === 1 ? '' : 's'} to settings.ini?\n\nA timestamped backup is created first.`)) return;
    sModel = await api('POST', '/api/settings', { changes });
    pendingChanges.clear(); renderSettings();
    setStatus('Saved. Backup: ' + sModel.backup, 'ok');
    const c = await api('GET', '/api/config');
    if (applyConfig(c, lastConfig)) await loadUags();
  });

  /* ---------- init ---------- */
  (guard(async () => {
    applyConfig(await api('GET', '/api/config'), null);
    await loadUags();
    poll();
  }))();
})();
