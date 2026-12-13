/* SideBot — вшитий автономний інтерфейс.
   Працює без сервера: усе, що потребує нативного рушія, іде через window.sidebot (WebBridge.swift). */
(function () {
  'use strict';

  /* ---------------- мова ---------------- */
  var EN = /^en/i.test(navigator.language || 'uk');
  function L(uk, en) { return EN ? en : uk; }

  /* ---------------- стан ---------------- */
  var state = {
    kind: 'state',
    version: '',
    build: '',
    serverURL: 'http://127.0.0.1:8080',
    serverMode: 'offline',
    serverAlive: null,
    cert: { configured: false, team: '', days: null, subject: '' },
    keepAlive: 'off',
    audio: false,
    location: false,
    vpn: 'unknown',
    vpnDetail: '',
    busyText: '',
    apps: [],
    android: [],
    pairing: [],
    sources: [],
    idroidURL: '',
    picked: null
  };
  var catalog = { loading: false, loaded: false, apps: [], sources: [], errors: [] };
  var ui = {
    tab: 'apps',
    catalogQuery: '',
    catalogSource: '',
    gamesQuery: '',
    gamesCat: 'all',
    jit: false,
    installing: {},
    expanded: {}
  };

  var term = {
    target: 'local',
    lines: [],
    history: [],
    index: 0,
    serverURL: '',
    remote: { checked: false, alive: false, terminal: false, detail: '' },
    busy: false
  };

  /* ---------------- дані ---------------- */
  var FEATURED = [
    {
      id: 'appwright', name: 'Appwright', dev: 'Blackpaw Studio', tag: L('IDE на iPhone', 'IDE on iPhone'),
      size: 62520869, icon: 'https://apps.blackpaw.studio/icon.png',
      url: 'https://apps.blackpaw.studio/ipa/Appwright-1.0-49.ipa',
      desc: L('SwiftUI-розробка просто на iPhone: справжній компілятор Swift і опційний AI-агент.',
             'Build SwiftUI apps on the iPhone with the real Swift compiler and an optional AI agent.')
    },
    {
      id: 'livecontainer', name: 'LiveContainer', dev: 'LiveContainer', tag: L('Контейнер', 'Container'),
      size: 4707271, icon: '',
      url: 'https://github.com/LiveContainer/LiveContainer/releases/latest/download/LiveContainer.ipa',
      desc: L('Класичний контейнер для .ipa без встановлення на робочий стіл.',
             'The classic container for .ipa files without installing to the Home Screen.')
    },
    {
      id: 'madeira', name: 'Madeira', dev: 'willfaust', tag: L('Windows-ігри', 'Windows games'),
      size: 186400561, icon: '',
      url: 'https://github.com/willfaust/Madeira/releases/latest/download/Madeira-0.2.0.ipa',
      desc: L('Windows-ігри (x86) на iPhone через FEX-Emu, Wine і DXMT.',
             'Run x86-64 Windows games on a jailed iPhone via FEX-Emu, Wine and DXMT.')
    },
    {
      id: 'sidestore', name: 'SideStore', dev: 'SideStore Team', tag: L('Магазин', 'Store'),
      size: 27770821, icon: '',
      url: 'https://github.com/SideStore/SideStore/releases/download/0.7.0-alpha/SideStore.ipa',
      desc: L('Магазин, який ставить .ipa без комп’ютера — той самий формат джерел, що й тут.',
             'The store that installs .ipa files without a computer — same source format as here.')
    }
  ];

  var DEFAULT_SOURCES = [
    { url: 'https://apps.sidestore.io/', name: 'SideStore Official' },
    { url: 'https://cdn.altstore.io/file/altstore/apps.json', name: 'AltStore' },
    { url: 'https://apps.blackpaw.studio/source.json', name: 'Blackpaw Studio' }
  ];

  /* iDroid: iOS у Docker на arm64 Linux. Стабільний образ і збірка з голови PR #1381 (Sileo + Procursus /var/jb). */
  var IDROID_RUN = 'docker run -d --name idroid --restart unless-stopped --platform linux/arm64 --security-opt seccomp=unconfined -p 8080:8080 --shm-size=4g -v idroid-data:/data ghcr.io/tiann/idroid:latest';
  var IDROID_SILEO = 'docker build --platform linux/arm64 -t idroid-sileo https://github.com/tiann/iDroid.git#refs/pull/1381/head && docker run -d --name idroid-sileo --restart unless-stopped --platform linux/arm64 --security-opt seccomp=unconfined -p 8080:8080 --shm-size=4g -v idroid-sileo-data:/data idroid-sileo';

  var GAMES = window.__SIDEBOT_GAMES__ || [];

  var COMMANDS = [
    ['sidebot://install?url=https://…/app.ipa', L('Завантажити й поставити .ipa у контейнер', 'Download and install an .ipa into the container')],
    ['sidebot://launch?guest=<bundle>&jit=1', L('Запустити гостьовий додаток (можна з JIT)', 'Launch a guest app (optionally with JIT)')],
    ['sidebot://refreshAll', L('Перепідписати всі додатки контейнера', 'Re-sign every app in the container')],
    ['sidebot://keepAlive?mode=audio', L('Утримання фону: off / audio / location / both', 'Background keep-alive: off / audio / location / both')],
    ['sidebot://certificate?url=…&password=…', L('Імпортувати .p12 за посиланням', 'Import a .p12 from a URL')],
    ['sidebot://open?tab=container', L('Відкрити вкладку: sidebot / container / android / settings', 'Open a tab: sidebot / container / android / settings')]
  ];

  /* ---------------- утиліти ---------------- */
  function $(id) { return document.getElementById(id); }
  function esc(s) {
    return String(s == null ? '' : s).replace(/[&<>"']/g, function (c) {
      return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c];
    });
  }
  function bytes(n) {
    if (!n || n < 0) return '';
    var units = ['Б', 'КБ', 'МБ', 'ГБ'];
    var i = 0; var v = n;
    while (v >= 1024 && i < units.length - 1) { v /= 1024; i++; }
    return (v >= 10 ? Math.round(v) : Math.round(v * 10) / 10) + ' ' + units[i];
  }
  function host(u) {
    try { return new URL(u).hostname.replace(/^www\./, ''); } catch (e) { return ''; }
  }
  function initials(name) {
    var parts = String(name || '?').trim().split(/\s+/);
    return (parts[0] || '?').slice(0, 1).toUpperCase() + (parts[1] ? parts[1].slice(0, 1).toUpperCase() : '');
  }
  function mount(html) { var v = $('view'); v.innerHTML = html; }
  function toast(text, level, ms) {
    if (!text) return;
    var wrap = $('toastWrap');
    var el = document.createElement('div');
    el.className = 'toast ' + (level || '');
    el.textContent = text;
    wrap.appendChild(el);
    setTimeout(function () {
      el.style.transition = 'opacity .25s'; el.style.opacity = '0';
      setTimeout(function () { el.remove(); }, 260);
    }, ms || 3200);
  }

  /* ---------------- міст ---------------- */
  var native = window.sidebot || null;
  function post(action, payload) {
    if (native && typeof native.post === 'function') {
      native.post(action, payload || {});
      return true;
    }
    previewAction(action, payload);
    return false;
  }
  function isNative() { return !!(native && typeof native.post === 'function'); }

  function handlePayload(p) {
    if (!p || typeof p !== 'object') return;
    if (p.event) { handleEvent(p); return; }
    for (var k in p) { if (Object.prototype.hasOwnProperty.call(p, k)) state[k] = p[k]; }
    if (Array.isArray(p.sources) && p.sources.length) {
      catalog.sources = p.sources;
    }
    renderChrome();
    if (ui.tab === 'catalog' && p.kind === 'state' && !catalog.loading && !catalog.loaded && isNative()) {
      requestCatalog();
    }
    render();
  }

  function handleEvent(e) {
    if (e.event === 'catalog') {
      catalog.loading = false;
      catalog.loaded = true;
      catalog.apps = e.apps || [];
      catalog.sources = e.sources || catalog.sources;
      catalog.errors = e.errors || [];
      ui.installing = {};
      if (ui.tab === 'catalog') render();
      return;
    }
    if (e.event === 'message') {
      // An install either finished or failed: stop the spinner on the catalog buttons.
      ui.installing = {};
      toast(e.text || '', e.level || '', e.ms);
      if (ui.tab === 'catalog') render();
      if (e.refresh) post('state');
      return;
    }
    if (e.event === 'server') {
      state.serverMode = e.alive ? 'server' : 'offline';
      state.serverAlive = !!e.alive;
      state.serverURL = e.url || state.serverURL;
      renderChrome();
      if (!e.alive) {
        toast(L('Сервер не відповідає — лишаємось в автономному режимі.', 'The server is not answering — staying offline.'), 'err');
        if (ui.serverSheet) closeSheet();
      }
      return;
    }
    if (e.event === 'vpn') {
      state.vpn = e.status || 'unknown';
      state.vpnDetail = e.detail || '';
      if (ui.tab === 'settings') render();
      return;
    }
    if (e.event === 'busy') {
      state.busyText = e.text || '';
      render();
      return;
    }
    if (e.event === 'terminal') {
      term.busy = false;
      var lines = e.lines || [];
      for (var i = 0; i < lines.length; i++) term.lines.push({ text: lines[i].text, kind: lines[i].kind || 'out' });
      if (!lines.length && e.cmd) term.lines.push({ text: L('(без виводу)', '(no output)'), kind: 'dim' });
      renderTermLines();
      return;
    }
    if (e.event === 'terminalRemote') {
      term.remote = { checked: true, alive: !!e.alive, terminal: !!e.terminal, detail: e.detail || '' };
      if (ui.tab === 'terminal') renderTerminal();
      return;
    }
    if (e.event === 'openSheet') { openSheet(e.html || ''); }
  }

  window.addEventListener('sidebot-state', function (ev) { handlePayload(ev.detail); });
  // sidebotReceive from the injected bridge dispatches 'sidebot-state'; no second listener is needed.

  /* ---------------- шапка ---------------- */
  function renderChrome() {
    var pill = $('modePill'), text = $('modeText'), dot = $('modeDot');
    pill.className = 'mode-pill';
    if (state.serverMode === 'checking') {
      pill.classList.add('checking');
      text.textContent = L('Перевіряю сервер…', 'Checking the server…');
    } else if (state.serverMode === 'server') {
      pill.classList.add('server');
      text.textContent = L('Сервер', 'Server') + ' · ' + host(state.serverURL);
    } else {
      text.textContent = L('Автономний режим', 'Offline mode');
      dot.className = 'dot';
    }
  }

  /* ---------------- вкладки ---------------- */
  function setTab(tab) {
    ui.tab = tab;
    var tabs = document.querySelectorAll('.tab');
    for (var i = 0; i < tabs.length; i++) tabs[i].classList.toggle('active', tabs[i].getAttribute('data-tab') === tab);
    render();
    if (tab === 'catalog' && !catalog.loaded && !catalog.loading) requestCatalog();
  }
  Array.prototype.forEach.call(document.querySelectorAll('.tab'), function (t) {
    t.addEventListener('click', function () { setTab(t.getAttribute('data-tab')); });
  });
  $('serverBtn').addEventListener('click', openServerSheet);
  $('modePill').addEventListener('click', openServerSheet);

  function render() {
    if (ui.tab === 'apps') renderApps();
    else if (ui.tab === 'catalog') renderCatalog();
    else if (ui.tab === 'games') renderGames();
    else if (ui.tab === 'android') renderAndroid();
    else if (ui.tab === 'terminal') renderTerminal();
    else renderSettings();
  }

  /* ---------------- Мої додатки ---------------- */
  function certBadge() {
    if (!state.cert || !state.cert.configured) {
      return '<span class="badge warn">' + L('.p12 не імпортовано', '.p12 not imported') + '</span>';
    }
    var days = state.cert.days;
    if (days === -1 || days == null) days = null;
    var cls = days != null && days <= 7 ? 'warn' : 'ok';
    var label = days != null ? L(days + ' дн.', days + ' d') : L('активний', 'active');
    return '<span class="badge ' + cls + '">' + esc(state.cert.team || 'Team') + ' · ' + label + '</span>';
  }

  function appRow(app, i) {
    var icon = app.icon
      ? '<div class="app-ic"><img alt="" src="' + esc(app.icon) + '"></div>'
      : '<div class="app-ic">' + esc(initials(app.name)) + '</div>';
    return '<div class="app-row">' + icon +
      '<div class="grow">' +
        '<p class="title">' + esc(app.name) + '</p>' +
        '<p class="meta mono">' + esc(app.bundle) + '</p>' +
        '<p class="meta">v' + esc(app.version || '—') + ' (' + esc(app.build || '—') + ')</p>' +
      '</div>' +
      '<div class="app-actions">' +
        '<button class="mini-btn' + (ui.jit ? ' jit' : '') + '" data-launch="' + esc(app.bundle) + '">' +
          '<svg viewBox="0 0 24 24" fill="currentColor"><path d="M8 5v14l11-7z"/></svg>' + (ui.jit ? 'JIT' : L('Запуск', 'Run')) +
        '</button>' +
        '<button class="mini-btn icon-only" data-remove="' + esc(app.bundle) + '" aria-label="' + L('Видалити', 'Remove') + '">' +
          '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M4 7h16M9 7V5h6v2M6 7l1 12h10l1-12"/></svg>' +
        '</button>' +
      '</div></div>';
  }

  function renderApps() {
    var apps = state.apps || [];
    var h = '';
    h += '<div class="sec-head"><div><h1 class="sec-title">' + L('Мої додатки', 'My apps') + '</h1>' +
         '<p class="sec-sub">' + L('Контейнер SideBot · підпис вашим .p12', 'SideBot container · signed with your .p12') + '</p></div>' +
         '<div class="spacer"></div><button class="chip' + (ui.jit ? ' active' : '') + '" id="jitToggle">JIT</button></div>';

    h += '<div class="stat-strip">' +
      '<div class="stat"><div class="k">' + L('Додатків', 'Apps') + '</div><div class="v">' + apps.length + '</div></div>' +
      '<div class="stat"><div class="k">' + L('Сертифікат', 'Certificate') + '</div><div class="v" style="font-size:12px;margin-top:5px">' + certBadge() + '</div></div>' +
      '</div>';

    h += '<div class="card glowcard"><div class="btn-row">' +
      '<button class="btn" id="importIpa"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M12 3v12"/><path d="M7 10l5 5 5-5"/><path d="M4 19h16"/></svg>' + L('Імпорт .ipa', 'Import .ipa') + '</button>' +
      '<button class="btn ghost" id="signAll"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M20 12a8 8 0 1 1-2.3-5.6"/><path d="M20 4v4h-4"/></svg>' + L('Підписати все', 'Re-sign all') + '</button>' +
      '</div>' +
      (!state.cert.configured
        ? '<div class="section-note" style="margin-bottom:0">' + L('Для встановлення й запуску потрібен ваш .p12 (той самий, яким підписано SideBot).', 'Installing and launching need your .p12 — the same certificate SideBot is signed with.') +
          ' <button class="mini-btn" id="importP12" style="margin-top:8px">' + L('Імпорт .p12', 'Import .p12') + '</button></div>'
        : '') +
      (state.busyText ? '<div class="divider"></div><div class="meta"><span class="spin"></span> ' + esc(state.busyText) + '</div>' : '') +
      '</div>';

    if (apps.length) {
      h += '<div class="card">' + apps.map(appRow).join('') + '</div>';
    } else {
      h += '<div class="empty"><div class="big">' + L('Контейнер порожній', 'The container is empty') + '</div>' +
           '<div class="small">' + L('Імпортуйте .ipa з Файлів — SideBot підпише його вашим .p12 і запустить у LiveProcess.', 'Import an .ipa from Files — SideBot signs it with your .p12 and runs it in LiveProcess.') + '</div>' +
           '<div style="margin-top:14px"><button class="btn ghost" id="importIpa2">' + L('Вибрати .ipa', 'Choose .ipa') + '</button></div></div>';
    }

    h += '<div class="section-note"><b>' + L('Чесно про межі.', 'Straight about the limits.') + '</b> ' +
         L('Встановлення .ipa напряму на робочий стіл iPhone і вхід в Apple ID потребують запущеного Minis або sidehost (там працює sideloader з Anisette). Без сервера тут працюють контейнер, підпис .p12, LiveProcess і JIT.',
           'Installing an .ipa straight to the iPhone Home Screen and signing in to Apple ID need a running Minis or sidehost (the sideloader with Anisette lives there). Without a server this screen still runs the container, .p12 signing, LiveProcess and JIT.') + '</div>';

    mount(h);
    bind('importIpa', function () { post('pickIpa'); });
    bind('importIpa2', function () { post('pickIpa'); });
    bind('importP12', openP12Sheet);
    bind('signAll', function () { post('signAll'); });
    bind('jitToggle', function () { ui.jit = !ui.jit; render(); });
    Array.prototype.forEach.call(document.querySelectorAll('[data-launch]'), function (b) {
      b.addEventListener('click', function () { launch(b.getAttribute('data-launch')); });
    });
    Array.prototype.forEach.call(document.querySelectorAll('[data-remove]'), function (b) {
      b.addEventListener('click', function () { askRemove(b.getAttribute('data-remove')); });
    });
  }

  function launch(bundle) {
    post('launch', { guest: bundle, jit: ui.jit });
    toast(L('Запускаю…', 'Starting…'), '', 1500);
  }

  function askRemove(bundle) {
    openSheet(
      '<h2>' + L('Видалити додаток?', 'Remove the app?') + '</h2>' +
      '<p class="lead mono">' + esc(bundle) + '</p>' +
      '<p class="lead">' + L('Дані додатка (його контейнер) залишаться — повторне встановлення їх підхопить.', 'The app’s data container is kept — reinstalling picks it up again.') + '</p>' +
      '<div class="actions"><button class="btn soft" data-act="close">' + L('Скасувати', 'Cancel') + '</button>' +
      '<button class="btn danger" data-act="remove">' + L('Видалити', 'Remove') + '</button></div>'
    );
    var btn = document.querySelector('[data-act="remove"]');
    btn.addEventListener('click', function () { closeSheet(); post('remove', { bundle: bundle }); });
  }

  /* ---------------- Каталог ---------------- */
  function requestCatalog() {
    catalog.loading = true;
    if (ui.tab === 'catalog') render();
    post('catalog');
  }

  function iconBox(name, icon, cls) {
    return '<div class="app-ic ' + (cls || '') + '">' +
      (icon ? '<img alt="" src="' + esc(icon) + '" onerror="this.parentNode.textContent=\'' + esc(initials(name)).replace(/'/g, '') + '\'">' : esc(initials(name))) +
      '</div>';
  }

  function featuredCard(a) {
    var installing = ui.installing['f:' + a.id];
    return '<div class="featured">' + iconBox(a.name, a.icon) +
      '<div class="grow" style="flex:1;min-width:0">' +
        '<p class="title">' + esc(a.name) + '</p>' +
        '<p class="meta">' + esc(a.dev) + (a.size ? ' · ' + bytes(a.size) : '') + '</p>' +
        '<p class="desc" style="font-size:11px;color:var(--muted);margin:4px 0 0;line-height:1.35">' + esc(a.desc) + '</p>' +
      '</div>' +
      '<button class="btn small" data-featured="' + esc(a.id) + '"' + (installing ? ' disabled' : '') + '>' +
        (installing ? '<span class="spin"></span>' : L('Встановити', 'Install')) + '</button>' +
      '</div>';
  }

  function catalogRow(a) {
    var installing = ui.installing[a.id];
    var meta = [a.dev, a.version ? 'v' + a.version : '', a.size ? bytes(a.size) : ''].filter(Boolean).join(' · ');
    return '<div class="app-card"><div class="row">' + iconBox(a.name, a.icon, 'sm') +
      '<div class="grow"><p class="title">' + esc(a.name) + '</p><p class="meta">' + esc(meta) + '</p></div></div>' +
      (a.desc ? '<div class="desc">' + esc(a.desc) + '</div>' : '') +
      '<div class="foot">' + (a.sourceName ? '<span class="badge">' + esc(a.sourceName) + '</span>' : '') +
        '<span class="spacer"></span>' +
        '<button class="btn small' + (installing ? '' : ' ghost') + '" data-catalog="' + esc(a.id) + '"' + (installing ? ' disabled' : '') + '>' +
        (installing ? '<span class="spin"></span> ' + L('Встановлюю…', 'Installing…') : L('В контейнер', 'Install')) + '</button>' +
      '</div></div>';
  }

  function renderCatalog() {
    var sources = (state.sources && state.sources.length) ? state.sources : DEFAULT_SOURCES;
    var q = ui.catalogQuery.trim().toLowerCase();
    var apps = catalog.apps.filter(function (a) {
      if (ui.catalogSource && a.sourceURL !== ui.catalogSource) return false;
      if (!q) return true;
      return (a.name + ' ' + (a.dev || '') + ' ' + (a.bundle || '')).toLowerCase().indexOf(q) >= 0;
    });

    var h = '';
    h += '<div class="sec-head"><div><h1 class="sec-title">' + L('Огляд', 'Browse') + '</h1>' +
         '<p class="sec-sub">' + L('Джерела AltStore / SideStore · завантаження нативно', 'AltStore / SideStore sources · downloaded natively') + '</p></div>' +
         '<div class="spacer"></div><button class="icon-btn" id="catRefresh" aria-label="Оновити">' +
         (catalog.loading ? '<span class="spin"></span>' : '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M20 12a8 8 0 1 1-2.3-5.6"/><path d="M20 4v4h-4"/></svg>') + '</button></div>';

    h += '<div class="search"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><circle cx="11" cy="11" r="7"/><path d="M21 21l-4.35-4.35"/></svg>' +
         '<input id="catSearch" type="search" placeholder="' + L('Назва, розробник або bundle ID…', 'Name, developer or bundle ID…') + '" value="' + esc(ui.catalogQuery) + '"></div>';

    h += '<div class="chips">' +
      '<button class="chip' + (ui.catalogSource ? '' : ' active') + '" data-source="">' + L('Усі джерела', 'All sources') + '</button>' +
      sources.map(function (s) {
        return '<button class="chip' + (ui.catalogSource === s.url ? ' active' : '') + '" data-source="' + esc(s.url) + '">' + esc(s.name || host(s.url)) + '</button>';
      }).join('') + '</div>';

    if (!q && !ui.catalogSource) {
      h += '<div style="display:flex;flex-direction:column;gap:9px;margin-bottom:14px">' + FEATURED.map(featuredCard).join('') + '</div>';
    }

    if (catalog.loading && !catalog.loaded) {
      h += '<div class="card"><div class="skeleton" style="margin-bottom:9px"></div><div class="skeleton" style="margin-bottom:9px"></div><div class="skeleton"></div></div>';
    } else if (apps.length) {
      h += '<div class="grid">' + apps.map(catalogRow).join('') + '</div>';
    } else {
      h += '<div class="empty"><div class="big">' + L('Нічого не знайдено', 'Nothing found') + '</div><div class="small">' +
        (catalog.errors.length ? L('Частина джерел не відповіла. Перевірте адресу або спробуйте ще раз.', 'Some sources did not answer. Check the address or try again.')
                               : L('Змініть запит або додайте інше джерело.', 'Change the query or add another source.')) + '</div></div>';
    }

    h += '<div class="card" style="margin-top:12px"><p class="setting-title">' + L('Додати джерело', 'Add a source') + '</p>' +
         '<p class="setting-sub" style="margin:4px 0 10px">' + L('Посилання на repo.json у форматі AltStore / SideStore.', 'A repo.json link in AltStore / SideStore format.') + '</p>' +
         '<div class="stack"><input class="field" id="srcUrl" placeholder="https://example.com/repo.json" autocapitalize="off" autocorrect="off" spellcheck="false">' +
         '<button class="btn small" id="srcAdd" style="flex:0 0 auto">+ ' + L('Додати', 'Add') + '</button></div>' +
         (sources.length ? '<div class="divider"></div>' + sources.map(function (s) {
           return '<div class="copy-row"><span class="code">' + esc(s.url) + '</span>' +
                  '<button data-removesource="' + esc(s.url) + '">' + L('Прибрати', 'Remove') + '</button></div>';
         }).join('') : '') +
         '</div>';

    h += '<div class="section-note"><b>' + L('Чесно про межі.', 'Straight about the limits.') + '</b> ' +
         L('Кнопка «В контейнер» качає .ipa нативно й підписує вашим .p12 — це працює без сервера. Оновлення «на місці» та встановлення на робочий стіл із Apple ID потребують Minis/sidehost.',
           '“Install” downloads the .ipa natively and signs it with your .p12 — that works without a server. In-place updates and Home Screen installs with an Apple ID need Minis/sidehost.') + '</div>';

    mount(h);
    bind('catRefresh', function () { requestCatalog(); });
    bind('srcAdd', function () {
      var v = ($('srcUrl') || {}).value || '';
      if (!/^https?:\/\//i.test(v.trim())) { toast(L('Потрібне посилання http(s)://…', 'An http(s):// link is required'), 'err'); return; }
      post('addSource', { url: v.trim() });
    });
    var search = $('catSearch');
    if (search) search.addEventListener('input', function () { ui.catalogQuery = search.value; renderCatalog(); setTimeout(function () { var s = $('catSearch'); if (s) { s.focus(); s.setSelectionRange(s.value.length, s.value.length); } }, 0); });
    Array.prototype.forEach.call(document.querySelectorAll('[data-source]'), function (b) {
      b.addEventListener('click', function () { ui.catalogSource = b.getAttribute('data-source'); renderCatalog(); });
    });
    Array.prototype.forEach.call(document.querySelectorAll('[data-featured]'), function (b) {
      b.addEventListener('click', function () { installFeatured(b.getAttribute('data-featured')); });
    });
    Array.prototype.forEach.call(document.querySelectorAll('[data-catalog]'), function (b) {
      b.addEventListener('click', function () { installCatalog(b.getAttribute('data-catalog')); });
    });
    Array.prototype.forEach.call(document.querySelectorAll('[data-removesource]'), function (b) {
      b.addEventListener('click', function () { post('removeSource', { url: b.getAttribute('data-removesource') }); });
    });
  }

  function installFeatured(id) {
    var a = FEATURED.filter(function (x) { return x.id === id; })[0];
    if (!a) return;
    ui.installing['f:' + id] = true;
    renderCatalog();
    post('catalogInstall', { url: a.url, name: a.name });
  }

  function installCatalog(id) {
    var a = catalog.apps.filter(function (x) { return x.id === id; })[0];
    if (!a) return;
    ui.installing[a.id] = true;
    renderCatalog();
    post('catalogInstall', { url: a.url, name: a.name });
  }

  /* ---------------- Ігри ---------------- */
  function gameCard(g) {
    var color = g.color || '#22d3ee';
    return '<div class="game-card">' +
      '<div class="game-tile" style="background:linear-gradient(135deg,' + esc(color) + ',#ffffff22)">' +
        (g.icon ? '<img alt="" src="' + esc(g.icon) + '" onerror="this.remove()">' : esc((g.name || '?').slice(0, 1).toUpperCase())) +
      '</div>' +
      '<div class="grow" style="flex:1;min-width:0"><p class="title">' + esc(g.name) + '</p>' +
      '<div class="desc">' + esc(g.desc || host(g.url)) + '</div>' +
      '<div class="meta" style="margin-top:4px">' + esc(host(g.url)) + (g.cat === 'os' ? ' · ' + L('веб-ОС', 'web OS') : '') + '</div></div>' +
      '<button class="btn small open" data-game="' + esc(g.id) + '">' + L('Грати', 'Play') + '</button>' +
      '</div>';
  }

  function idroidScript() {
    return [
      '#!/usr/bin/env bash',
      'set -euo pipefail',
      '# SideBot → ARM64 Linux VM → Docker → iOS environment. Run as root.',
      '# usage: setup-sidebot.sh [stable|packages]',
      'MODE="${1:-stable}"',
      'if ! command -v docker >/dev/null 2>&1; then',
      '  curl -fsSL https://get.docker.com | sh',
      'fi',
      'systemctl enable --now docker || true',
      'if [ "$MODE" = "packages" ]; then',
      '  docker rm -f idroid-sileo 2>/dev/null || true',
      '  docker build --platform linux/arm64 -t idroid-sileo https://github.com/tiann/iDroid.git#refs/pull/1381/head',
      '  docker run -d --name idroid-sileo --restart unless-stopped --platform linux/arm64 \\',
      '    --security-opt seccomp=unconfined -p 8080:8080 --shm-size=4g -v idroid-sileo-data:/data idroid-sileo',
      'else',
      '  docker rm -f idroid 2>/dev/null || true',
      '  docker run -d --name idroid --restart unless-stopped --platform linux/arm64 \\',
      '    --security-opt seccomp=unconfined -p 8080:8080 --shm-size=4g -v idroid-data:/data \\',
      '    ghcr.io/tiann/idroid:latest',
      'fi',
      'echo "SideBot iOS environment ready: http://<VM-IP>:8080 (first boot downloads ~11 GB of firmware from Apple)"',
      ''
    ].join('\n');
  }

  function idroidCloudInit() {
    var script = idroidScript().split('\n').map(function (line) { return line ? '      ' + line : ''; }).join('\n');
    return [
      '#cloud-config',
      '# SideBot → Linux VM → Docker → iOS environment (port 8080, --shm-size=4g).',
      '# Paste into the VM cloud-init (Ubuntu Server 24.04 arm64).',
      'package_update: true',
      'packages:',
      '  - docker.io',
      '  - curl',
      'write_files:',
      '  - path: /usr/local/bin/setup-sidebot.sh',
      "    permissions: '0755'",
      '    content: |',
      script,
      'runcmd:',
      '  - [ bash, /usr/local/bin/setup-sidebot.sh ]',
      ''
    ].join('\n');
  }

  function idroidCard() {
    var saved = state.idroidURL || '';
    return '<div class="card glowcard">' +
      '<div class="row"><div class="app-ic" style="background:linear-gradient(135deg,rgba(255,255,255,.18),rgba(0,229,255,.14))">' +
        '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" style="width:22px;height:22px"><path d="M12 3v9"/><path d="M8 6c0 3 1.8 4.5 4 4.5S16 9 16 6"/><path d="M6.5 21c.4-4 2.6-6 5.5-6s5.1 2 5.5 6Z"/></svg></div>' +
        '<div class="grow"><p class="title">Linux / Docker · iOS</p><p class="meta">' + L('arm64 Linux · порт 8080 · 8+ ГБ RAM', 'arm64 Linux · port 8080 · 8+ GB RAM') + '</p></div></div>' +
      '<div class="desc" style="font-size:11.5px;color:var(--muted);line-height:1.4;margin-top:8px">' +
        L('Повний iOS у контейнері на arm64 Linux без емуляції CPU. Стабільний образ; збірка з гілки з пакетним менеджером усередині додає /var/jb. RAM не обмежуємо — контейнер бере пам’ять хоста, спільна пам’ять 4 ГБ.', 'Full iOS in a container on arm64 Linux with no CPU emulation. The stable image; a build from the branch with the package manager adds /var/jb. RAM is not capped — the container uses the host’s memory, shared memory 4 GB.') + '</div>' +
      '<div class="divider"></div>' +
      '<div class="setting-sub" style="margin-bottom:4px">' + L('Стабільний образ', 'Stable image') + '</div>' +
      '<div class="code" style="background:rgba(4,8,18,.8);border:1px solid rgba(56,189,248,.2);border-radius:10px;padding:9px 10px">' + esc(IDROID_RUN) + '</div>' +
      '<div class="btn-row" style="margin-top:8px"><button class="btn small ghost" data-copy-idroid="stable">' + L('Копіювати команду', 'Copy command') + '</button>' +
      '<button class="btn small ghost" data-run-idroid="stable">' + L('Виконати на сервері', 'Run on the server') + '</button></div>' +
      '<div class="setting-sub" style="margin:12px 0 4px">' + L('З пакетним менеджером усередині (збірка з гілки)', 'With the package manager inside (build from the branch)') + '</div>' +
      '<div class="code" style="background:rgba(4,8,18,.8);border:1px solid rgba(56,189,248,.2);border-radius:10px;padding:9px 10px">' + esc(IDROID_SILEO) + '</div>' +
      '<div class="btn-row" style="margin-top:8px"><button class="btn small ghost" data-copy-idroid="sileo">' + L('Копіювати команду', 'Copy command') + '</button>' +
      '<button class="btn small ghost" data-run-idroid="sileo">' + L('Виконати на сервері', 'Run on the server') + '</button></div>' +
      '<div class="divider"></div>' +
      '<div class="setting-sub" style="margin-bottom:6px">' + L('Адреса потоку (Tailscale, sidehost або 127.0.0.1:8080)', 'Stream address (Tailscale, sidehost or 127.0.0.1:8080)') + '</div>' +
      '<div class="stack"><input class="field" id="idroidAddr" value="' + esc(saved) + '" placeholder="http://100.x.y.z:8080" autocapitalize="off" autocorrect="off" spellcheck="false" inputmode="url">' +
      '<button class="btn small" id="idroidOpen" style="flex:0 0 auto">' + L('Відкрити iOS-середовище', 'Open the iOS environment') + '</button></div>' +
      '<div class="section-note" style="margin-bottom:0">' + L('Контейнер має бути на arm64 Linux (5.13+) з 8+ ГБ вільної RAM і ~40 ГБ диска; перший старт качає ~11 ГБ прошивки з серверів Apple. Потік відкривається тут, у WKWebView; «‹» повертає до SideBot.', 'The container needs arm64 Linux (5.13+) with 8+ GB free RAM and ~40 GB disk; the first boot downloads ~11 GB of firmware from Apple’s servers. The stream opens here in the WKWebView; “‹” returns to SideBot.') + '</div>' +
      '<div class="divider"></div>' +
      '<div class="setting-title">' + L('Локально в Linux VM', 'Locally in a Linux VM') + '</div>' +
      '<div class="desc" style="font-size:11.5px;color:var(--muted);line-height:1.4;margin-top:6px">' +
        L('ARM64 Linux VM на iPhone: експортуйте конфіг (Ubuntu 24.04 arm64), він сам ставить Docker і піднімає iOS-середовище на порту 8080, потім відкрийте 127.0.0.1:8080 тут.', 'An ARM64 Linux VM on the iPhone: export the config (Ubuntu 24.04 arm64); it installs Docker and starts the iOS environment on port 8080, then open 127.0.0.1:8080 here.') + '</div>' +
      '<div class="btn-row" style="margin-top:10px">' +
        '<button class="btn small ghost" id="idroidExport">' + L('Експортувати конфіг для Linux VM', 'Export Linux VM config') + '</button>' +
        '<button class="btn small ghost" id="idroidUTM">' + L('Відкрити Linux VM', 'Open the Linux VM') + '</button>' +
        '<button class="btn small ghost" id="idroidSwipterm">' + L('Термінал Linux · підняти Docker', 'Linux terminal · start Docker') + '</button>' +
        '<button class="btn small" id="idroidLocal">' + L('Відкрити iOS (127.0.0.1:8080)', 'Open iOS (127.0.0.1:8080)') + '</button>' +
      '</div>' +
      '<div class="section-note" style="margin-bottom:0;border-color:rgba(255,180,84,.28)">' +
        L('Чесно: локальна VM на iPhone потребує JIT (увімкніть його для застосунку, який її запускає) і прав на пам’ять — або запуску через наш контейнер. Без апаратної віртуалізації на iOS вона помітно повільніша за хмарний ARM64-сервер.', 'Straight: a local VM on the iPhone needs JIT (enabled for the app that runs it) and memory entitlements — or running it through our container. With no hardware virtualization available on iOS, it is noticeably slower than a cloud ARM64 server.') + '</div>' +
      '</div>';
  }

  function bindIDroid() {
    Array.prototype.forEach.call(document.querySelectorAll('[data-copy-idroid]'), function (b) {
      b.addEventListener('click', function () {
        var text = b.getAttribute('data-copy-idroid') === 'sileo' ? IDROID_SILEO : IDROID_RUN;
        if (navigator.clipboard && navigator.clipboard.writeText) {
          navigator.clipboard.writeText(text).then(function () { toast(L('Скопійовано', 'Copied'), 'ok', 1400); }, function () { post('copy', { text: text }); });
        } else { post('copy', { text: text }); }
      });
    });
    Array.prototype.forEach.call(document.querySelectorAll('[data-run-idroid]'), function (b) {
      b.addEventListener('click', function () {
        var text = b.getAttribute('data-run-idroid') === 'sileo' ? IDROID_SILEO : IDROID_RUN;
        term.target = 'remote';
        term.serverURL = term.serverURL || state.serverURL;
        term.busy = true;
        setTab('terminal');
        termWrite(text);
      });
    });
    bind('idroidOpen', function () {
      var input = $('idroidAddr');
      var url = input ? input.value.trim() : '';
      if (!url) { toast(L('Вкажіть адресу потоку.', 'Enter the stream address.'), 'err'); return; }
      if (!/^https?:\/\//i.test(url)) url = 'http://' + url;
      post('setIdroidURL', { url: url });
      post('browse', { url: url });
    });
    bind('idroidExport', function () {
      post('exportCloudInit', { files: [
        { name: 'user-data.yaml', content: idroidCloudInit() },
        { name: 'setup-sidebot.sh', content: idroidScript() }
      ] });
      toast(L('Готово: Share Sheet із user-data.yaml і setup-sidebot.sh', 'Ready: Share Sheet with user-data.yaml and setup-sidebot.sh'), 'ok', 2600);
    });
    bind('idroidUTM', function () { post('openApp', { scheme: 'utm://' }); });
    bind('idroidSwipterm', function () {
      post('openApp', { scheme: 'swipterm://' });
      toast(L('Docker без обмеження RAM (--shm-size=4g). Потім — «Відкрити iOS».', 'Docker with no RAM cap (--shm-size=4g). Then “Open iOS”.'), '', 3200);
    });
    bind('idroidLocal', function () {
      post('setIdroidURL', { url: 'http://127.0.0.1:8080' });
      post('browse', { url: 'http://127.0.0.1:8080' });
    });
  }

  function renderGames() {
    var cats = [
      ['all', L('Усі', 'All')], ['os', L('ОС / Root', 'OS / Root')], ['action', L('Екшн', 'Action')],
      ['racing', L('Гонки', 'Racing')], ['sport', L('Спорт', 'Sports')], ['arcade', L('Аркади', 'Arcade')],
      ['classic', L('Класика', 'Classics')], ['shooter', L('Шутери', 'Shooters')]
    ];
    var q = ui.gamesQuery.trim().toLowerCase();
    var items = GAMES.filter(function (g) {
      if (ui.gamesCat !== 'all') {
        if (ui.gamesCat === 'os' && g.cat !== 'os') return false;
        if (ui.gamesCat !== 'os' && g.cat !== ui.gamesCat) return false;
      }
      if (!q) return true;
      return ((g.name || '') + ' ' + (g.desc || '')).toLowerCase().indexOf(q) >= 0;
    });

    var h = '';
    h += '<div class="sec-head"><div><h1 class="sec-title">' + L('Ігри та веб-ОС', 'Games & web OS') + '</h1>' +
         '<p class="sec-sub">' + L('Відкриваються тут, у WebView · без встановлення', 'Open right here in the WebView · nothing to install') + '</p></div></div>';

    h += '<div class="search"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><circle cx="11" cy="11" r="7"/><path d="M21 21l-4.35-4.35"/></svg>' +
         '<input id="gameSearch" type="search" placeholder="' + L('Пошук ігор…', 'Search games…') + '" value="' + esc(ui.gamesQuery) + '"></div>';

    h += idroidCard();

    h += '<div class="chips">' + cats.map(function (c) {
      return '<button class="chip' + (ui.gamesCat === c[0] ? ' active' : '') + '" data-cat="' + c[0] + '">' + c[1] + '</button>';
    }).join('') + '</div>';

    h += items.length
      ? '<div class="grid">' + items.map(gameCard).join('') + '</div>'
      : '<div class="empty"><div class="big">' + L('Нічого не знайдено', 'Nothing found') + '</div></div>';

    h += '<div class="section-note" style="margin-top:12px">' + L('Кнопка «Грати» відкриває сторінку в цьому WebView; стрілка «‹» у SideBot повертає до автономного меню. Частина портів важка для iPhone і потребує свіжого Safari/WebGPU.', '“Play” opens the page in this WebView; SideBot’s “‹” button brings you back to the offline menu. Some ports are heavy for an iPhone and need a recent Safari/WebGPU.') + '</div>';

    mount(h);
    bindIDroid();
    var search = $('gameSearch');
    if (search) search.addEventListener('input', function () { ui.gamesQuery = search.value; renderGames(); setTimeout(function () { var s = $('gameSearch'); if (s) { s.focus(); s.setSelectionRange(s.value.length, s.value.length); } }, 0); });
    Array.prototype.forEach.call(document.querySelectorAll('[data-cat]'), function (b) {
      b.addEventListener('click', function () { ui.gamesCat = b.getAttribute('data-cat'); renderGames(); });
    });
    Array.prototype.forEach.call(document.querySelectorAll('[data-game]'), function (b) {
      b.addEventListener('click', function () {
        var g = GAMES.filter(function (x) { return x.id === b.getAttribute('data-game'); })[0];
        if (g) post('browse', { url: g.url });
      });
    });
  }

  /* ---------------- Android ---------------- */
  function androidRow(a) {
    var report = a.verdict
      ? '<span class="badge ' + (/ok|native|java|web/i.test(a.verdict) ? 'ok' : 'warn') + '">' + esc(a.verdict) + '</span>'
      : '<span class="badge">' + L('не сканували', 'not scanned') + '</span>';
    var open = ui.expanded['a:' + a.id];
    return '<div class="card" style="padding:12px">' +
      '<div class="row"><div class="app-ic" style="background:linear-gradient(135deg,rgba(71,235,140,.25),rgba(0,229,255,.18))">' +
        '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" style="width:22px;height:22px"><path d="M5 16v-4a7 7 0 0 1 14 0v4a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2Z"/><path d="M8 8 6.5 5M16 8l1.5-3"/></svg></div>' +
        '<div class="grow"><p class="title">' + esc(a.name) + '</p><p class="meta">' + (a.abis && a.abis.length ? esc(a.abis.join(', ')) : 'APK') + '</p>' +
        '<div style="margin-top:5px">' + report + '</div></div>' +
        '<button class="mini-btn icon-only" data-apk-toggle="' + esc(a.id) + '" aria-label="Деталі">' +
          '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M6 9l6 6 6-6"/></svg></button></div>' +
      (open ? '<div class="divider"></div><div class="kv"><span class="k">' + L('Звіт', 'Report') + '</span><span class="v" style="max-width:62%">' + esc(a.summary || '—') + '</span></div>' : '') +
      '<div class="btn-row" style="margin-top:10px">' +
        '<button class="btn small ghost" data-apk-scan="' + esc(a.id) + '">' + L('Сканувати', 'Scan') + '</button>' +
        '<button class="btn small" data-apk-run="' + esc(a.id) + '">' + L('Спробувати запуск', 'Try running') + '</button>' +
        '<button class="btn small danger" data-apk-remove="' + esc(a.id) + '" style="flex:0 0 auto">' + L('Видалити', 'Remove') + '</button>' +
      '</div></div>';
  }

  function renderAndroid() {
    var list = state.android || [];
    var h = '';
    h += '<div class="sec-head"><div><h1 class="sec-title">Android / APK</h1>' +
         '<p class="sec-sub">' + L('SideBot Android · сканування й експериментальний запуск', 'SideBot Android · scan and experimental run') + '</p></div></div>';

    h += '<div class="card glowcard"><div class="btn-row">' +
      '<button class="btn" id="apkImport"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M12 3v12"/><path d="M7 10l5 5 5-5"/><path d="M4 19h16"/></svg>' + L('Імпорт .apk', 'Import .apk') + '</button>' +
      '</div><div class="setting-sub" style="margin-top:10px">' + L('Рушій SideBot Android читає ABI, Dex і нативні бібліотеки, а потім пробує завантажити arm64-бібліотеки APK у JIT-пам’ять.', 'The SideBot Android engine reads ABIs, Dex and native libraries, then tries to load the APK’s arm64 libraries into JIT memory.') + '</div></div>';

    if (list.length) h += list.map(androidRow).join('');
    else h += '<div class="empty"><div class="big">' + L('Жодного APK', 'No APK yet') + '</div><div class="small">' + L('Імпортуйте .apk — SideBot покаже, що потрібно, щоб його запустити.', 'Import an .apk — SideBot shows what running it would take.') + '</div></div>';

    h += '<div class="section-note"><b>' + L('Чесно про межі.', 'Straight about the limits.') + '</b> ' +
         L('Сканування точне. Запуск — експериментальний: більшість APK поки не відкриваються, і екран прямо про це каже. Це не залежить від того, чи запущений Minis.', 'The scan is exact. The run is experimental: most APKs do not open yet, and the screen says so plainly. This does not depend on Minis running.') + '</div>';

    mount(h);
    bind('apkImport', function () { post('apkImport'); });
    Array.prototype.forEach.call(document.querySelectorAll('[data-apk-scan]'), function (b) {
      b.addEventListener('click', function () { post('apkScan', { id: b.getAttribute('data-apk-scan') }); });
    });
    Array.prototype.forEach.call(document.querySelectorAll('[data-apk-run]'), function (b) {
      b.addEventListener('click', function () { post('apkAttempt', { id: b.getAttribute('data-apk-run') }); });
    });
    Array.prototype.forEach.call(document.querySelectorAll('[data-apk-remove]'), function (b) {
      b.addEventListener('click', function () { post('apkRemove', { id: b.getAttribute('data-apk-remove') }); });
    });
    Array.prototype.forEach.call(document.querySelectorAll('[data-apk-toggle]'), function (b) {
      b.addEventListener('click', function () {
        var id = b.getAttribute('data-apk-toggle');
        ui.expanded['a:' + id] = !ui.expanded['a:' + id];
        renderAndroid();
      });
    });
  }

  /* ---------------- Термінал ---------------- */
  function termWrite(cmd) {
    if (!cmd || !cmd.trim()) return;
    if (cmd.trim().toLowerCase() === 'clear' && term.target === 'local') {
      term.lines = []; renderTermLines(); return;
    }
    term.lines.push({ text: '$ ' + cmd, kind: 'cmd' });
    term.history.push(cmd);
    term.index = term.history.length;
    term.busy = true;
    renderTermLines();
    var url = (term.serverURL || state.serverURL || '');
    post('terminal', { cmd: cmd, target: term.target, url: url });
  }

  function renderTermLines() {
    var out = $('termOut');
    if (!out) return;
    if (!term.lines.length) {
      out.innerHTML = '<div class="cline dim">SideBot Terminal · введіть help</div>';
      return;
    }
    out.innerHTML = term.lines.map(function (l) {
      return '<div class="cline ' + (l.kind || 'out') + '">' + esc(l.text) + '</div>';
    }).join('');
    out.scrollTop = out.scrollHeight;
  }

  function renderTerminal() {
    term.serverURL = term.serverURL || state.serverURL;
    var remote = term.remote;
    var status = term.target === 'remote'
      ? (remote.checked
          ? (remote.alive
              ? '<span class="badge ' + (remote.terminal ? 'ok' : 'warn') + '">' + (remote.terminal ? L('сервер · /terminal є', 'server · /terminal found') : L('сервер є · /terminal немає', 'server up · no /terminal')) + '</span>'
              : '<span class="badge bad">' + L('сервер не відповідає', 'server not answering') + '</span>')
          : '<span class="badge">' + L('не перевірено', 'not checked') + '</span>')
      : '<span class="badge ok">' + L('локально в SideBot.ipa', 'local to SideBot.ipa') + '</span>';

    var h = '';
    h += '<div class="sec-head"><div><h1 class="sec-title">' + L('Термінал', 'Terminal') + '</h1>' +
         '<p class="sec-sub">' + L('Локальні команди · shell на підключеному сервері', 'Local commands · shell on the connected server') + '</p></div>' +
         '<div class="spacer"></div><button class="icon-btn" id="termClearBtn" aria-label="' + L('Очистити', 'Clear') + '">' +
         '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M4 7h16M9 7V5h6v2M6 7l1 12h10l1-12"/></svg></button></div>';

    h += '<div class="term-bar"><div class="seg" style="flex:0 0 190px">' +
      '<button data-target="local"' + (term.target === 'local' ? ' class="active"' : '') + '>' + L('Локально', 'Local') + '</button>' +
      '<button data-target="remote"' + (term.target === 'remote' ? ' class="active"' : '') + '>' + L('Сервер', 'Server') + '</button></div>' + status + '</div>';

    if (term.target === 'remote') {
      h += '<div class="card" style="padding:12px">' +
        '<div class="stack"><input class="field addr" id="termAddr" value="' + esc(term.serverURL) + '" placeholder="http://100.x.y.z:8080" autocapitalize="off" autocorrect="off" spellcheck="false" inputmode="url">' +
        '<button class="btn small ghost" id="termCheck" style="flex:0 0 auto">' + L('Перевірити', 'Check') + '</button>' +
        '<button class="btn small" id="termOpen" style="flex:0 0 auto">' + L('/terminal', '/terminal') + '</button></div>' +
        '<div class="setting-sub" style="margin-top:8px">' + (remote.checked && remote.detail ? esc(remote.detail) : L('Minis, sidehost або адреса по Tailscale. Команди йдуть у POST /terminal; якщо API немає — відкрийте веб-консоль.', 'Minis, sidehost or a Tailscale address. Commands go to POST /terminal; without that API, open the web console instead.')) + '</div></div>';
    }

    h += '<div class="console-wrap">' +
      '<div class="console-head"><span class="console-dot" style="background:#ff5f7a"></span><span class="console-dot" style="background:#ffb454"></span><span class="console-dot" style="background:#47eb8c"></span>' +
      '<span class="meta" style="margin-left:6px">' + (term.target === 'local' ? 'sidebot@iphone' : esc(host(term.serverURL))) + '</span></div>' +
      '<div class="console-out" id="termOut"></div>' +
      '<div class="console-in"><span class="prompt">sidebot›</span>' +
      '<input id="termInput" autocomplete="off" autocapitalize="off" autocorrect="off" spellcheck="false" enterkeyhint="send" placeholder="' + L('команда…', 'command…') + '">' +
      '<button class="send" id="termSend" aria-label="' + L('Виконати', 'Run') + '"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round"><path d="M4 12h15M13 6l6 6-6 6"/></svg></button></div></div>';

    h += '<div class="chips" style="margin-top:12px">' + ['help', 'status', 'apps', 'cert', 'ping', 'files', 'linux', 'clear'].map(function (c) {
      return '<button class="chip" data-termcmd="' + c + '">' + c + '</button>';
    }).join('') + '</div>';

    h += '<div class="btn-row" style="margin-top:10px">' +
      '<button class="btn small ghost" id="termSwipterm">' + L('Термінал Linux · Docker', 'Linux terminal · Docker') + '</button>' +
      '<button class="btn small ghost" id="termIDroidLocal">' + L('iOS 127.0.0.1:8080', 'iOS 127.0.0.1:8080') + '</button>' +
      '<button class="btn small ghost" id="termIDroidCmd">linux</button>' +
      '</div>';

    h += '<div class="section-note"><b>' + L('Чесно про межі.', 'Straight about the limits.') + '</b> ' +
      L('Локальні команди (help, status, apps, cert, ping, files, linux, clear) керують самим SideBot.ipa: контейнером, .p12, VPN, фоном, файлами в Documents. Linux/shell-команди (ls, ps, docker, apt…) виконуються тільки на підключеному сервері — Minis або sidehost — і в пісочниці iPhone не працюють.', 'Local commands (help, status, apps, cert, ping, files, linux, clear) control SideBot.ipa itself: the container, .p12, VPN, background and files in Documents. Linux/shell commands (ls, ps, docker, apt…) run only on the connected server — Minis or sidehost — and cannot run inside the iPhone sandbox.') + '</div>';

    mount(h);
    renderTermLines();
    var input = $('termInput');
    if (input) {
      input.addEventListener('keydown', function (e) {
        if (e.key === 'Enter') { e.preventDefault(); termWrite(input.value); input.value = ''; }
        else if (e.key === 'ArrowUp') { if (term.index > 0) { term.index--; input.value = term.history[term.index] || ''; } e.preventDefault(); }
        else if (e.key === 'ArrowDown') { if (term.index < term.history.length) { term.index++; input.value = term.history[term.index] || ''; } e.preventDefault(); }
      });
    }
    bind('termSend', function () { var i = $('termInput'); if (i) { termWrite(i.value); i.value = ''; } });
    bind('termClearBtn', function () { term.lines = []; renderTermLines(); });
    bind('termSwipterm', function () { post('openApp', { scheme: 'swipterm://' }); });
    bind('termIDroidLocal', function () {
      post('setIdroidURL', { url: 'http://127.0.0.1:8080' });
      post('browse', { url: 'http://127.0.0.1:8080' });
    });
    bind('termIDroidCmd', function () { termWrite('linux'); });
    bind('termCheck', function () {
      var a = $('termAddr'); if (a) term.serverURL = a.value.trim();
      term.remote = { checked: false, alive: false, terminal: false, detail: '' };
      post('terminalCheck', { url: term.serverURL });
      toast(L('Перевіряю сервер…', 'Checking the server…'), '', 1500);
    });
    bind('termOpen', function () {
      var a = $('termAddr'); var url = a ? a.value.trim() : term.serverURL;
      if (!url) { toast(L('Вкажіть адресу сервера.', 'Enter the server address.'), 'err'); return; }
      post('terminalOpen', { url: url });
    });
    Array.prototype.forEach.call(document.querySelectorAll('[data-target]'), function (b) {
      b.addEventListener('click', function () {
        term.target = b.getAttribute('data-target');
        if (term.target === 'remote' && !term.remote.checked) post('terminalCheck', { url: term.serverURL || state.serverURL });
        renderTerminal();
      });
    });
    Array.prototype.forEach.call(document.querySelectorAll('[data-termcmd]'), function (b) {
      b.addEventListener('click', function () { termWrite(b.getAttribute('data-termcmd')); });
    });
  }

  /* ---------------- Налаштування ---------------- */
  function vpnBadge() {
    if (state.vpn === 'up') return '<span class="badge ok">10.7.0.1 · ' + esc(state.vpnDetail || L('працює', 'up')) + '</span>';
    if (state.vpn === 'down') return '<span class="badge warn">10.7.0.1 · ' + L('немає', 'down') + '</span>';
    return '<span class="badge">' + L('не перевірено', 'not checked') + '</span>';
  }

  function renderSettings() {
    var cert = state.cert || {};
    if (cert.days === -1) cert = { configured: cert.configured, team: cert.team, subject: cert.subject, days: null };
    var h = '';
    h += '<div class="sec-head"><div><h1 class="sec-title">' + L('Налаштування', 'Settings') + '</h1>' +
         '<p class="sec-sub">' + L('Сертифікат, фон, VPN, сервер', 'Certificate, background, VPN, server') + '</p></div></div>';

    /* сертифікат */
    h += '<div class="card"><p class="setting-title">' + L('Підпис', 'Signing') + '</p>';
    h += '<div class="setting-row"><div class="grow"><div class="setting-title">' +
      (cert.configured ? esc(cert.team || L('Сертифікат', 'Certificate')) : L('Сертифікат не імпортовано', 'No certificate imported')) +
      '</div><div class="setting-sub">' +
      (cert.configured
        ? (cert.days != null ? L(cert.days + ' дн. до кінця дії', cert.days + ' days left') : L('термін дії невідомий', 'expiry unknown')) +
          (cert.subject ? ' · ' + esc(cert.subject) : '')
        : L('Гостьові .ipa підписуються вашим .p12.', 'Guest .ipa files are signed with your .p12.')) +
      '</div></div>' + (cert.configured ? '<span class="badge ok">✓</span>' : '<span class="badge warn">!</span>') + '</div>';
    h += '<div class="btn-row" style="margin-top:12px">' +
      '<button class="btn small' + (cert.configured ? ' ghost' : '') + '" id="setP12">' + L('Імпорт .p12', 'Import .p12') + '</button>' +
      (cert.configured ? '<button class="btn small ghost" id="setCertCheck">' + L('Перевірити', 'Check') + '</button>' +
        '<button class="btn small danger" id="setCertRemove" style="flex:0 0 auto">' + L('Прибрати', 'Remove') + '</button>' : '') +
      '</div></div>';

    /* фон */
    h += '<div class="card"><p class="setting-title">' + L('Утримання фону', 'Background keep-alive') + '</p>' +
      '<p class="setting-sub" style="margin:4px 0 10px">' + L('Тримає SideBot живим, коли екран вимкнено.', 'Keeps SideBot alive with the screen off.') + '</p>' +
      '<div class="seg" id="segKeep">' +
        segBtn('off', L('Вимк.', 'Off')) + segBtn('audio', L('Аудіо', 'Audio')) +
        segBtn('location', L('Локація', 'Location')) + segBtn('both', L('Разом', 'Both')) +
      '</div>' +
      '<div class="setting-sub" style="margin-top:8px">' + L('Аудіо: тихий луп · Локація: безперервні оновлення', 'Audio: silent loop · Location: continuous updates') + '</div></div>';

    /* VPN */
    h += '<div class="card"><div class="setting-row"><div class="grow"><div class="setting-title">Loopback VPN · 10.7.0.1</div>' +
      '<div class="setting-sub">' + L('Потрібен для інструментів парування й налагодження.', 'Needed for pairing and debugging tools.') + '</div></div>' + vpnBadge() + '</div>' +
      '<div class="btn-row" style="margin-top:12px"><button class="btn small" id="setVpn">' + L('Увімкнути тунель', 'Enable the tunnel') + '</button>' +
      '<button class="btn small ghost" id="setVpnCheck">' + L('Перевірити', 'Check') + '</button></div></div>';

    /* сервер */
    h += '<div class="card"><p class="setting-title">' + L('Сервер SideBot', 'SideBot server') + '</p>' +
      '<p class="setting-sub" style="margin:4px 0 10px">' + L('127.0.0.1:8080 для Minis, або адреса sidehost.', '127.0.0.1:8080 for Minis, or your sidehost address.') + '</p>' +
      '<div class="stack"><input class="field" id="setServer" value="' + esc(state.serverURL) + '" autocapitalize="off" autocorrect="off" spellcheck="false" placeholder="http://127.0.0.1:8080">' +
      '<button class="btn small" id="setServerGo" style="flex:0 0 auto">' + L('Відкрити', 'Open') + '</button></div>' +
      '<div class="setting-sub" style="margin-top:8px">' + L('Зараз: ', 'Now: ') + (state.serverMode === 'server' ? L('сервер відповідає', 'server is up') : L('автономний режим', 'offline mode')) + '</div></div>';

    /* файли */
    h += '<div class="card"><p class="setting-title">' + L('Файли', 'Files') + '</p>' +
      '<p class="setting-sub" style="margin:4px 0 10px">' + L('Сертифікат і файл парування підхоплюються з Documents автоматично.', 'A certificate and pairing file are picked up from Documents automatically.') + '</p>' +
      '<div class="btn-row"><button class="btn small ghost" id="setPair">' + L('Імпорт парування', 'Import pairing') + '</button></div>' +
      ((state.pairing && state.pairing.length)
        ? '<div class="divider"></div>' + state.pairing.map(function (n) { return '<div class="kv"><span class="k mono">' + esc(n) + '</span><span class="v">✓</span></div>'; }).join('')
        : '<div class="setting-sub" style="margin-top:8px">' + L('Файлів парування немає.', 'No pairing files yet.') + '</div>') + '</div>';

    /* команди */
    h += '<div class="card"><p class="setting-title">' + L('Команди та URL-схеми', 'Commands and URL schemes') + '</p>' +
      '<div style="margin-top:6px">' + COMMANDS.map(function (c) {
        return '<div class="copy-row"><div style="flex:1;min-width:0"><div class="code">' + esc(c[0]) + '</div>' +
               '<div class="setting-sub">' + esc(c[1]) + '</div></div>' +
               '<button data-copy="' + esc(c[0]) + '">' + L('Копіювати', 'Copy') + '</button></div>';
      }).join('') + '</div></div>';

    /* про додаток */
    h += '<div class="card"><p class="setting-title">' + L('Про додаток', 'About') + '</p>' +
      '<div class="kv"><span class="k">SideBot</span><span class="v">' + esc(state.version || '1.0') + '</span></div>' +
      '<div class="kv"><span class="k">' + L('Рушій', 'Runtime') + '</span><span class="v">LiveContainer · LiveProcess</span></div>' +
      '<div class="kv"><span class="k">' + L('Інтерфейс', 'Interface') + '</span><span class="v">' + L('вшитий автономний', 'embedded offline') + '</span></div>' +
      '<div class="kv"><span class="k">' + L('Сервер', 'Server') + '</span><span class="v mono">' + esc(state.serverURL) + '</span></div>' +
      '</div>';

    h += '<div class="section-note"><b>' + L('Що працює без сервера.', 'What works without a server.') + '</b> ' +
         L('Контейнер і запуск .ipa, підпис .p12, перепідписування, JIT, Android/APK-сканування, ігри та веб-ОС, налаштування фону й VPN. Сервер (Minis/sidehost) потрібен для встановлення на робочий стіл, входу в Apple ID і частини автоматики.', 'Container and .ipa launch, .p12 signing, re-signing, JIT, Android/APK scan, games and web OS, background and VPN settings. The server (Minis/sidehost) is needed for Home Screen installs, Apple ID sign-in and some automation.') + '</div>';

    mount(h);
    bind('setP12', openP12Sheet);
    bind('setCertCheck', function () { post('certCheck'); });
    bind('setCertRemove', function () {
      openSheet('<h2>' + L('Прибрати сертифікат?', 'Remove the certificate?') + '</h2>' +
        '<p class="lead">' + L('Гостьові додатки не запускатимуться, доки не імпортуєте .p12 знову.', 'Guest apps will not launch until a .p12 is imported again.') + '</p>' +
        '<div class="actions"><button class="btn soft" data-act="close">' + L('Скасувати', 'Cancel') + '</button>' +
        '<button class="btn danger" id="confirmCertRemove">' + L('Прибрати', 'Remove') + '</button></div>');
      bind('confirmCertRemove', function () { closeSheet(); post('removeCert'); });
    });
    bind('setVpn', function () { state.vpn = 'checking'; renderSettings(); post('vpn'); });
    bind('setVpnCheck', function () { state.vpn = 'checking'; renderSettings(); post('vpnStatus'); });
    bind('setPair', function () { post('pickPairing'); });
    bind('setServerGo', function () { connectTo(($('setServer') || {}).value); });
    Array.prototype.forEach.call(document.querySelectorAll('#segKeep button'), function (b) {
      b.addEventListener('click', function () { state.keepAlive = b.getAttribute('data-mode'); renderSettings(); post('keepAlive', { mode: state.keepAlive }); });
    });
    Array.prototype.forEach.call(document.querySelectorAll('[data-copy]'), function (b) {
      b.addEventListener('click', function () {
        var text = b.getAttribute('data-copy');
        if (navigator.clipboard && navigator.clipboard.writeText) {
          navigator.clipboard.writeText(text).then(function () { toast(L('Скопійовано', 'Copied'), 'ok', 1400); }, function () { post('copy', { text: text }); });
        } else { post('copy', { text: text }); }
      });
    });
  }

  function segBtn(mode, label) {
    return '<button data-mode="' + mode + '"' + (state.keepAlive === mode ? ' class="active"' : '') + '>' + label + '</button>';
  }

  /* ---------------- сервер ---------------- */
  function openServerSheet() {
    ui.serverSheet = true;
    openSheet(
      '<button class="close" data-act="close" aria-label="' + L('Закрити', 'Close') + '"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M6 6l12 12M18 6L6 18"/></svg></button>' +
      '<h2>' + L('Підключити сервер', 'Connect a server') + '</h2>' +
      '<p class="lead">' + L('SideBot зараз показує вшитий автономний інтерфейс. Якщо Minis або sidehost запущено — вкажіть адресу: сторінка відкриється з тим самим JS-мостом.', 'SideBot is showing its embedded offline interface. If Minis or a sidehost is running, enter its address: the page opens with the same JS bridge.') + '</p>' +
      '<span class="label">' + L('Адреса', 'Address') + '</span>' +
      '<input class="field" id="srvInput" value="' + esc(state.serverURL) + '" placeholder="http://127.0.0.1:8080" autocapitalize="off" autocorrect="off" spellcheck="false" inputmode="url">' +
      '<div class="preset"><button data-preset="http://127.0.0.1:8080">127.0.0.1:8080</button>' +
      '<button data-preset="http://localhost:8080">localhost:8080</button>' +
      '<button data-preset="http://10.7.0.1:8080">10.7.0.1:8080</button></div>' +
      '<div class="actions"><button class="btn" id="srvGo">' + L('Перевірити й відкрити', 'Check and open') + '</button>' +
      '<button class="btn soft" data-act="close" style="flex:0 0 auto">' + L('Пізніше', 'Later') + '</button></div>' +
      '<p class="lead" id="srvHint" style="margin:12px 0 0"></p>'
    );
    bind('srvGo', function () { connectTo(($('srvInput') || {}).value); });
    Array.prototype.forEach.call(document.querySelectorAll('[data-preset]'), function (b) {
      b.addEventListener('click', function () { var i = $('srvInput'); if (i) i.value = b.getAttribute('data-preset'); });
    });
  }

  function connectTo(url) {
    var v = String(url || '').trim();
    if (!v) { toast(L('Вкажіть адресу сервера.', 'Enter the server address.'), 'err'); return; }
    if (!/:\/\//.test(v)) v = 'http://' + v;
    state.serverMode = 'checking';
    state.serverURL = v;
    renderChrome();
    var hint = $('srvHint');
    if (hint) hint.innerHTML = '<span class="spin"></span> ' + L('Перевіряю, чи відповідає сервер…', 'Checking whether the server answers…');
    post('connect', { url: v });
  }

  /* ---------------- сертифікат ---------------- */
  function openP12Sheet() {
    openSheet(
      '<button class="close" data-act="close" aria-label="' + L('Закрити', 'Close') + '"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M6 6l12 12M18 6L6 18"/></svg></button>' +
      '<h2>' + L('Імпорт .p12', 'Import .p12') + '</h2>' +
      '<p class="lead">' + L('Введіть пароль сертифіката, потім виберіть файл .p12. Він збережеться в Keychain, а не у Файлах.', 'Enter the certificate password, then choose the .p12 file. It is stored in the Keychain, not in Files.') + '</p>' +
      '<span class="label">' + L('Пароль', 'Password') + '</span>' +
      '<input class="field" id="p12Pass" type="password" placeholder="' + L('Пароль .p12', '.p12 password') + '" autocapitalize="off" autocorrect="off" spellcheck="false">' +
      '<div class="actions"><button class="btn" id="p12Go">' + L('Вибрати .p12', 'Choose .p12') + '</button>' +
      '<button class="btn soft" data-act="close" style="flex:0 0 auto">' + L('Скасувати', 'Cancel') + '</button></div>' +
      '<p class="lead" style="margin:12px 0 0">' + L('Якщо .p12 уже лежить у Documents (наприклад, його поклав sideloader через HouseArrest), SideBot підхопить його сам при старті — пароль береться з cert_password.txt.', 'If a .p12 already sits in Documents (for example pushed by the sideloader over HouseArrest), SideBot picks it up on launch — the password comes from cert_password.txt.') + '</p>'
    );
    bind('p12Go', function () {
      var pass = ($('p12Pass') || {}).value || '';
      closeSheet();
      post('pickP12', { password: pass });
    });
  }

  /* ---------------- sheet ---------------- */
  function openSheet(html) {
    $('sheetBody').innerHTML = html;
    $('sheetWrap').hidden = false;
    Array.prototype.forEach.call($('sheetBody').querySelectorAll('[data-act="close"]'), function (b) {
      b.addEventListener('click', closeSheet);
    });
  }
  function closeSheet() {
    $('sheetWrap').hidden = true;
    $('sheetBody').innerHTML = '';
    ui.serverSheet = false;
  }
  $('sheetWrap').addEventListener('click', function (e) {
    if (e.target && e.target.getAttribute && e.target.getAttribute('data-close')) closeSheet();
  });

  function bind(id, fn) { var el = $(id); if (el) el.addEventListener('click', fn); }

  /* ---------------- попередній перегляд без нативного моста ---------------- */
  function previewAction(action, payload) {
    if (action === 'state') return;
    if (action === 'catalog') {
      catalog.apps = [
        { id: 'p1', name: 'SideStore', dev: 'SideStore Team', version: '0.6.2', size: 28873303, bundle: 'com.SideStore.SideStore', sourceName: 'SideStore Official', sourceURL: DEFAULT_SOURCES[0].url, url: '' },
        { id: 'p2', name: 'Delta', dev: 'Riley Testut', version: '2.0.1', size: 207457043, bundle: 'com.rileytestut.Delta', sourceName: 'AltStore', sourceURL: DEFAULT_SOURCES[1].url, url: '' },
        { id: 'p3', name: 'Appwright', dev: 'Blackpaw Studio', version: '1.0', size: 62520869, bundle: 'studio.blackpaw.appwright', sourceName: 'Blackpaw Studio', sourceURL: DEFAULT_SOURCES[2].url, url: '' }
      ];
      catalog.loaded = true; catalog.loading = false; catalog.sources = DEFAULT_SOURCES;
      renderCatalog();
      return;
    }
    toast(L('Дія «' + action + '» доступна у застосунку.', 'The “' + action + '” action is available in the app.'), '', 1800);
  }

  if (!isNative()) {
    state.version = '1.0';
    state.cert = { configured: true, team: 'A1B2C3D4E5', days: 284, subject: 'iPhone Distribution: Oleg' };
    state.serverMode = 'offline';
    state.keepAlive = 'audio';
    state.vpn = 'down';
    state.sources = DEFAULT_SOURCES;
    state.apps = [
      { bundle: 'com.example.player', name: 'VLC', version: '8.2.0', build: '820', icon: '' },
      { bundle: 'com.example.notes', name: 'Notes+', version: '1.4', build: '14', icon: '' }
    ];
    state.android = [{ id: 'a1', name: 'Subway Surfers', verdict: 'native', summary: 'arm64 libraries found: libunity.so, libil2cpp.so', abis: ['arm64-v8a'] }];
    state.pairing = ['ALTPairingFile.mobiledevicepairing'];
  }

  /* ---------------- старт ---------------- */
  renderChrome();
  setTab('apps');
  if (isNative()) post('state');
})();
