// Second Hand site. Plain JS, no dependencies.
// Every moving part is a "runner": it only advances while it is on screen,
// the tab is visible, and nobody pressed Pause. Reduced motion shows still frames.
(() => {
  const $ = (id) => document.getElementById(id);
  const root = document.documentElement;
  const reduce = matchMedia('(prefers-reduced-motion: reduce)').matches;
  const io = 'IntersectionObserver' in window;
  let pausedAll = false;
  const runners = [];

  const runner = (el, onVisible) => {
    const r = { visible: !io, paused: false, token: 0 };
    r.active = () => !pausedAll && !r.paused && r.visible && !document.hidden;
    r.wait = (ms) => new Promise((resolve) => {
      let last = performance.now(), spent = 0;
      const loop = (t) => {
        if (r.active()) spent += Math.min(t - last, 100);
        last = t;
        if (spent >= ms) resolve(); else requestAnimationFrame(loop);
      };
      requestAnimationFrame(loop);
    });
    if (el && io) {
      new IntersectionObserver(([e]) => {
        r.visible = e.isIntersecting;
        el.classList.toggle('offscreen', !e.isIntersecting);
        if (onVisible) onVisible(r.visible);
      }, { rootMargin: '60px' }).observe(el);
    }
    runners.push(r);
    return r;
  };

  // Positioning helpers: put a cursor on a point inside a stage element.
  const rel = (stage, rect, dx, dy) => {
    const a = stage.getBoundingClientRect();
    return [rect.left - a.left + rect.width * dx, rect.top - a.top + rect.height * dy];
  };
  const moveTo = (el, x, y) => { el.style.setProperty('--x', `${x}px`); el.style.setProperty('--y', `${y}px`); return [x, y]; };
  const place = (stage, el, target, dx = 0.5, dy = 0.5) => moveTo(el, ...rel(stage, target.getBoundingClientRect(), dx, dy));
  const placeAfterText = (stage, el, target) => {
    const range = document.createRange();
    range.selectNodeContents(target);
    const b = range.getBoundingClientRect();
    const [x, y] = rel(stage, b, 1, 0.5);
    return moveTo(el, x + b.width * 0.2 + 4, y);
  };
  // Freeze a cursor mid-move (for pauses), and let it continue later.
  const freeze = (el) => { const t = getComputedStyle(el).transform; el.style.transition = 'none'; el.style.transform = t; };
  const thaw = (el) => { el.style.transition = ''; void el.offsetWidth; el.style.transform = ''; };

  /* ---------- Clock ---------- */
  const hands = ['s', 'm', 'h'];
  const setClock = () => {
    const now = new Date();
    const s = now.getSeconds() + now.getMilliseconds() / 1000;
    const m = now.getMinutes() * 60 + s;
    const h = (now.getHours() % 12) * 3600 + m;
    root.style.setProperty('--ds', `-${s}s`);
    root.style.setProperty('--dm', `-${m}s`);
    root.style.setProperty('--dh', `-${h}s`);
    // Restart the animations so they pick up the new phase.
    hands.forEach((k) => {
      const g = document.querySelector(`.dial .hand-${k}`);
      if (!g) return;
      g.style.animation = 'none'; void g.getBoundingClientRect(); g.style.animation = '';
    });
    return s;
  };
  setClock();
  const dial = $('dial');
  if (dial && io && !reduce) {
    new IntersectionObserver(([e]) => {
      root.classList.toggle('clock-off', !e.isIntersecting);
      if (e.isIntersecting) setClock();
    }).observe(dial);
  }
  document.addEventListener('visibilitychange', () => { if (!document.hidden) setClock(); });
  document.querySelectorAll('.mbtime').forEach((el) => {
    el.textContent = new Date().toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' });
  });

  /* ---------- The sweep: second hand leaves the clock and becomes the cursor ---------- */
  const sweep = (cursor, stage, x, y) => new Promise((resolve) => {
    const hand = $('hand-s');
    if (!hand || reduce || !hand.animate) return resolve(false);
    const svg = hand.ownerSVGElement.getBoundingClientRect();
    const s = stage.getBoundingClientRect();
    const tx = s.left + x, ty = s.top + y;
    if (svg.top < 0 || ty > innerHeight || ty < 0) return resolve(false);
    const cx = svg.left + svg.width / 2, cy = svg.top + svg.height / 2;
    const R = (svg.width / 2) * 0.88;
    const dist = Math.hypot(tx - cx, ty - cy);
    const now = new Date();
    const a0 = (now.getSeconds() + now.getMilliseconds() / 1000) * 6;
    let a1 = (Math.atan2(tx - cx, -(ty - cy)) * 180) / Math.PI;
    while (a1 < a0) a1 += 360;
    while (a1 - a0 > 360) a1 -= 360;
    const line = document.createElement('div');
    line.className = 'sweep';
    Object.assign(line.style, { left: `${cx + scrollX}px`, top: `${cy + scrollY - R}px`, height: `${R}px` });
    document.body.append(line);
    hand.classList.add('lent');
    const k = (a, sc, clip, easing) => ({ transform: `rotate(${a}deg) scaleY(${sc})`, clipPath: `inset(0 0 ${clip}% 0)`, easing });
    const anim = line.animate([
      k(a0, 1, 0, 'cubic-bezier(.55,0,.25,1)'),
      { offset: 0.42, ...k(a1, 1, 0, 'cubic-bezier(.4,0,.2,1)') },
      { offset: 0.72, ...k(a1, dist / R, 0, 'cubic-bezier(.6,0,.4,1)') },
      k(a1, dist / R, 100),
    ], { duration: 1050, fill: 'forwards' });
    setTimeout(() => cursor.classList.remove('hidden'), 790);
    anim.onfinish = () => {
      line.remove();
      hand.classList.add('back');
      hand.classList.remove('lent');
      setTimeout(() => hand.classList.remove('back'), 450);
      resolve(true);
    };
  });

  /* ---------- Hero demo ---------- */
  const heroDemo = () => {
    const screen = $('screen');
    if (!screen) return;
    const R = runner(screen);
    const agent = $('agent'), user = $('user'), ring = $('ring');
    const task = $('task'), pstate = $('pstate'), say = $('say'), steps = [...$('step').children], log = $('log');
    const rows = [...screen.querySelectorAll('.row')];
    const originals = rows.map((r) => r.querySelector('.name').textContent);
    const ask = 'Rename these photos by the date they were taken.';
    const note = (t) => { const li = document.createElement('li'); li.textContent = t; log.append(li); };
    const click = (x, y) => {
      Object.assign(ring.style, { left: `${x}px`, top: `${y}px` });
      ring.classList.remove('go'); void ring.offsetWidth; ring.classList.add('go');
    };
    const caption = async (n, text, my) => {
      steps.forEach((t, i) => { t.classList.toggle('on', i < n - 1); t.classList.toggle('now', i === n - 1); });
      if (reduce || say.textContent === '') { say.textContent = text; return; }
      say.classList.add('out');
      await R.wait(180);
      if (my !== undefined && my !== R.token) return;
      say.textContent = text;
      say.classList.remove('out');
    };
    const setState = (st, label) => { screen.dataset.state = st; pstate.textContent = label; };
    const startPoint = () => { const a = screen.getBoundingClientRect(); return [a.width * 0.78, a.height * 0.62]; };

    const reset = () => {
      rows.forEach((r, i) => { r.classList.remove('sel', 'look'); r.querySelector('.name').textContent = originals[i]; });
      task.textContent = ''; log.textContent = '';
      user.style.opacity = '0';
      setState('idle', 'Ready');
      moveTo(agent, ...startPoint());
      const a = screen.getBoundingClientRect();
      moveTo(user, a.width * 0.98, a.height * 1.05);
    };
    const type = async (el, text, per, my) => {
      for (const ch of text) { if (my !== R.token) return; el.textContent += ch; await R.wait(per); }
    };
    const rename = async (i, my) => {
      const row = rows[i], name = row.querySelector('.name');
      const [x, y] = placeAfterText(screen, agent, name);
      await R.wait(900);
      if (my !== R.token) return;
      click(x, y);
      rows.forEach((r) => r.classList.remove('sel', 'look'));
      row.classList.add('sel');
      await R.wait(420);
      name.textContent = '';
      await type(name, `${row.dataset.date}.jpg`, 55, my);
      if (my === R.token) note(`Renamed ${originals[i]}`);
    };

    const run = async () => {
      const my = ++R.token;
      reset();
      await caption(1, 'It reads what you asked for.', my);
      await type(task, ask, 30, my);
      await R.wait(500);
      if (my !== R.token) return;
      setState('working', 'Working');
      caption(2, 'It looks over the folder: eight photos, all called IMG-something.', my);
      place(screen, agent, rows[5].querySelector('.name'), 0.6);
      await R.wait(1300);
      place(screen, agent, rows[1].querySelector('.date'), 0.2);
      await R.wait(1100);
      if (my !== R.token) return;
      caption(3, 'It checks the date on the first one. 14 June.', my);
      place(screen, agent, rows[0].querySelector('.date'), 0.55, 0.7);
      rows[0].classList.add('look');
      await R.wait(1700);
      if (my !== R.token) return;
      caption(4, 'It clicks the name and types the new one.', my);
      await rename(0, my);
      await R.wait(600);
      if (my !== R.token) return;
      caption(5, 'Done. Next photo, 15 June.', my);
      place(screen, agent, rows[1].querySelector('.date'), 0.55, 0.7);
      rows[1].classList.add('look');
      await R.wait(1100);
      await rename(1, my);
      await R.wait(400);
      if (my !== R.token) return;
      placeAfterText(screen, agent, rows[2].querySelector('.name'));
      await R.wait(500);
      if (my !== R.token) return;
      user.style.opacity = '1';
      place(screen, user, rows[4].querySelector('.date'), 0.6);
      await R.wait(450);
      freeze(agent);
      setState('paused', 'Paused');
      note('Paused: you moved the mouse');
      caption(6, 'You reached for your mouse, so it let go at once. It’s waiting for you.', my);
      await R.wait(4800);
      thaw(agent);
      if (my === R.token) run();
    };

    const still = () => {
      R.token++;
      reset();
      task.textContent = ask;
      [0, 1].forEach((i) => { rows[i].querySelector('.name').textContent = `${rows[i].dataset.date}.jpg`; note(`Renamed ${originals[i]}`); });
      rows[1].classList.add('sel');
      placeAfterText(screen, agent, rows[1].querySelector('.name'));
      user.style.opacity = '1';
      place(screen, user, rows[4].querySelector('.date'), 0.6);
      setState('paused', 'Paused');
      note('Paused: you moved the mouse');
      caption(6, 'You reached for your mouse, so it let go at once. It’s waiting for you.');
    };

    if (reduce) { still(); addEventListener('resize', still); return; }
    reset();
    agent.classList.add('hidden');
    // Let the words settle, then the hand travels to the demo and becomes the cursor.
    setTimeout(async () => {
      const [x, y] = startPoint();
      await sweep(agent, screen, x, y);
      agent.classList.remove('hidden');
      run();
    }, 380);
  };

  /* ---------- What you can ask it ---------- */
  const asker = () => {
    const box = $('asker'), list = $('asks');
    if (!box || !list) return;
    const sq = (c) => `<span class="sq" style="background:${c}"></span>`;
    const data = [
      {
        before: `<ul><li>${sq('#9fb7c9')}IMG_4012.jpg</li><li>${sq('#c9b48f')}IMG_4013.jpg</li><li>${sq('#8fae94')}IMG_4019.jpg</li><li class="dim">37 more</li></ul>`,
        after: `<ul><li>${sq('#9fb7c9')}2026-06-14.jpg</li><li>${sq('#c9b48f')}2026-06-15.jpg</li><li>${sq('#8fae94')}2026-06-15 (2).jpg</li><li class="dim">37 more</li></ul>`,
      },
      {
        before: `<div class="mail"><p><b>From Dana</b></p><p>Hi, please send it to 12 Elm Street, Leeds, LS2 7AB. My order number is 4471.</p></div>`,
        after: `<div class="field"><span>Name</span><span>Dana</span></div><div class="field"><span>Street</span><span>12 Elm Street</span></div><div class="field"><span>Postcode</span><span>LS2 7AB</span></div><div class="field"><span>Order</span><span>4471</span></div>`,
      },
      {
        before: `<ul><li>Tab 1: Lisbon, $412</li><li>Tab 2: Lisbon, $389</li><li>Tab 3: Lisbon, $455</li></ul>`,
        after: `<ul><li class="dim">Tab 1: $412</li><li class="hl">Tab 2: $389, the cheapest</li><li class="dim">Tab 3: $455</li></ul>`,
      },
      {
        before: `<div class="slips"><div class="slip"><b>Grocer</b>23.40</div><div class="slip"><b>Chemist</b>8.15</div><div class="slip"><b>Hardware</b>41.00</div></div>`,
        after: `<table><tr><td>Grocer</td><td>23.40</td></tr><tr><td>Chemist</td><td>8.15</td></tr><tr><td>Hardware</td><td>41.00</td></tr><tr class="total"><td>Total</td><td>72.55</td></tr></table>`,
      },
      {
        before: `<ul><li>Ava essay.docx</li><li>Ben essay.docx</li><li>Cal essay.docx</li><li class="dim">and 24 more</li></ul>`,
        after: `<ul><li><span class="folder"></span>Ava</li><li><span class="folder"></span>Ben</li><li><span class="folder"></span>Cal</li><li class="dim">and 24 more</li></ul>`,
      },
      {
        before: `<div class="slides"><div class="slide" style="font-family:var(--serif)">Term dates</div><div class="slide" style="font-family:var(--mono)">Reading list</div><div class="slide" style="font-family:cursive">Field trip</div></div>`,
        after: `<div class="slides"><div class="slide">Term dates</div><div class="slide">Reading list</div><div class="slide">Field trip</div></div>`,
      },
    ];
    const items = [...list.children];
    const buttons = items.map((li, i) => {
      const b = document.createElement('button');
      b.type = 'button';
      b.textContent = li.textContent;
      b.setAttribute('aria-pressed', 'false');
      b.addEventListener('click', () => { pinned = true; show(i, true); });
      li.textContent = '';
      li.append(b);
      return b;
    });
    const cmd = $('cmd-text'), before = $('before'), after = $('after');
    const cards = [before.parentElement, after.parentElement];
    const R = runner(box);
    let pinned = false;
    // The visual is decorative; this keeps the pairing available to screen readers.
    const live = document.createElement('p');
    live.className = 'sr-only';
    live.setAttribute('aria-live', 'polite');
    list.after(live);

    const show = async (i, byHand) => {
      const my = ++R.token;
      buttons.forEach((b, j) => b.setAttribute('aria-pressed', String(i === j)));
      const text = items[i].textContent;
      before.innerHTML = data[i].before;
      after.innerHTML = data[i].after;
      if (byHand) live.textContent = `Example: ${text}`;
      if (reduce) { cmd.textContent = text; cards.forEach((c) => c.classList.remove('wait')); return; }
      cards.forEach((c) => c.classList.add('wait'));
      cmd.textContent = '';
      for (const ch of text) { if (my !== R.token) return; cmd.textContent += ch; await R.wait(26); }
      await R.wait(250); if (my !== R.token) return;
      cards[0].classList.remove('wait');
      await R.wait(800); if (my !== R.token) return;
      cards[1].classList.remove('wait');
      await R.wait(pinned ? 9000 : 3200); if (my !== R.token) return;
      pinned = false;
      show((i + 1) % data.length);
    };
    show(0);
  };

  /* ---------- You stay in charge: the try-it scene ---------- */
  const scene = () => {
    const el = $('scene');
    if (!el) return;
    const R = runner(el);
    const agent = $('s-agent'), text = $('mail-text'), send = $('send-btn'), logEl = $('scene-log');
    const card = $('ask-card'), banner = $('banner'), bannerText = $('banner-text'), bannerBtn = $('banner-btn'), status = $('scene-status');
    const reply = 'Yes, Thursday works for me. See you at ten.';
    let state = 'idle', answer = null, armed = true, lastEsc = 0;
    const log = (t) => { const li = document.createElement('li'); li.textContent = t; logEl.append(li); while (logEl.children.length > 5) logEl.firstChild.remove(); };
    const setState = (s) => { state = s; el.dataset.state = s; };
    const showBanner = (msg, btn, fn) => {
      bannerText.textContent = msg; bannerBtn.textContent = btn; bannerBtn.onclick = fn;
      banner.hidden = false; status.textContent = msg;
    };

    const reset = () => {
      text.textContent = ''; logEl.textContent = '';
      send.textContent = 'Send'; send.classList.remove('sent');
      card.hidden = true; banner.hidden = true;
      const a = el.getBoundingClientRect();
      moveTo(agent, a.width * 0.75, a.height * 0.8);
    };
    const loop = async (fromButton) => {
      const my = ++R.token;
      R.paused = false; armed = !fromButton;
      reset();
      setState('working');
      await R.wait(700); if (my !== R.token) return;
      log('Opened the reply');
      place(el, agent, $('mail-text').parentElement, 0.15, 0.2);
      await R.wait(1000); if (my !== R.token) return;
      el.classList.add('typing');
      for (const ch of reply) { if (my !== R.token) return; text.textContent += ch; await R.wait(55); }
      el.classList.remove('typing');
      log('Typed the reply');
      place(el, agent, send, 0.6, 0.6);
      await R.wait(1000); if (my !== R.token) return;
      setState('waiting');
      card.hidden = false;
      log('Asked before sending');
      status.textContent = 'It asks: send this email to Sam? Choose Send or Don’t send.';
      const yes = await new Promise((res) => { answer = res; });
      answer = null;
      if (my !== R.token) return;
      card.hidden = true;
      setState('working');
      if (yes) { send.textContent = 'Sent'; send.classList.add('sent'); log('You said yes: sent'); status.textContent = 'Sent, because you said yes.'; }
      else { log('You said no: not sent'); status.textContent = 'Not sent. It will ask what to do instead.'; }
      await R.wait(3200);
      if (my === R.token) loop(!armed);
    };
    $('allow').addEventListener('click', () => answer && answer(true));
    $('deny').addEventListener('click', () => answer && answer(false));

    const pause = (why) => {
      if (state !== 'working') return;
      R.paused = true; setState('paused'); freeze(agent);
      log(why === 'esc' ? 'Paused: you pressed Esc' : 'Paused: you moved the mouse');
      showBanner(why === 'esc' ? 'Paused. Press Esc again to stop.' : 'Paused. You took over.', 'Carry on', resume);
    };
    const resume = () => {
      banner.hidden = true; status.textContent = 'Carrying on.';
      thaw(agent); R.paused = false; setState('working');
      armed = false; // wait until the pointer leaves before pausing on touch again
    };
    const stop = () => {
      R.token++; R.paused = false;
      if (answer) { answer = null; }
      card.hidden = true; setState('stopped'); el.classList.remove('typing');
      log('Stopped: Esc pressed twice');
      showBanner('Stopped. Esc twice ends the task.', 'Start again', () => { banner.hidden = true; loop(true); });
    };

    el.addEventListener('pointerleave', () => { armed = true; });
    el.addEventListener('pointermove', (e) => {
      if (e.pointerType === 'mouse' && armed && !e.target.closest('button')) pause('mouse');
    });
    el.addEventListener('pointerdown', (e) => { if (!e.target.closest('button')) { armed = true; pause('mouse'); } });
    el.addEventListener('keydown', (e) => {
      if (e.key === 'Escape' || e.key === 'Tab' || e.target.closest('button')) return;
      if (e.key.length === 1 || e.key.startsWith('Arrow')) { e.preventDefault(); pause('key'); }
    });
    document.addEventListener('keydown', (e) => {
      if (e.key !== 'Escape' || !R.visible || state === 'stopped' || state === 'idle') return;
      const now = performance.now();
      if (now - lastEsc < 1000) { lastEsc = 0; stop(); return; }
      lastEsc = now;
      if (state === 'working') pause('esc');
      else if (state === 'paused') bannerText.textContent = 'Paused. Press Esc again to stop.';
    });

    if (reduce) {
      // A still frame: the question is up, waiting for an answer. Buttons still work.
      reset();
      text.textContent = reply;
      log('Opened the reply'); log('Typed the reply'); log('Asked before sending');
      place(el, agent, send, 0.6, 0.6);
      setState('waiting'); card.hidden = false;
      $('allow').onclick = () => { card.hidden = true; send.textContent = 'Sent'; send.classList.add('sent'); log('You said yes: sent'); };
      $('deny').onclick = () => { card.hidden = true; log('You said no: not sent'); };
      return;
    }
    let started = false;
    const start = () => { if (!started) { started = true; loop(); } };
    if (io) new IntersectionObserver(([e]) => { if (e.isIntersecting) start(); }, { threshold: 0.4 }).observe(el);
    else start();
  };

  /* ---------- Bring your own brain: the race ---------- */
  const race = () => {
    const box = $('race'), lanesEl = $('lanes'), btn = $('race-btn');
    if (!box) return;
    const R = runner(box);
    const lanes = [...lanesEl.children].map((lane) => {
      const stage = document.createElement('div');
      stage.className = 'lane-stage';
      stage.setAttribute('aria-hidden', 'true');
      let ticks = '';
      for (let i = 0; i < 12; i++) ticks += `<line class="ld-tick" x1="0" y1="-17" x2="0" y2="-${i % 3 ? 15 : 13.5}" transform="rotate(${i * 30})"/>`;
      stage.innerHTML = `<svg class="lane-dial" viewBox="-20 -20 40 40"><circle class="ld-face" r="19"/>${ticks}<line class="ld-hand" x1="0" y1="3" x2="0" y2="-15"/><circle class="ld-cap" r="1.6"/></svg>
        <p class="lane-time"><span>0.00</span><small>s</small></p><span class="lane-ok">OK</span><span class="lane-bar"><i></i></span>
        <svg class="cursor agent" viewBox="0 0 16 22"><path d="M1 1v17l4.5-4.2 3 6.7 2.6-1.2-3-6.6H14z" stroke-width="1.3" stroke-linejoin="round"/></svg>`;
      lane.append(stage);
      const t = parseFloat(lane.dataset.t);
      const sr = document.createElement('span');
      sr.className = 'sr-only';
      sr.textContent = `: first click after ${t === 3 ? 'about 3' : t} seconds`;
      lane.querySelector('.lane-name').append(sr);
      return {
        lane, stage, t,
        hand: stage.querySelector('.ld-hand'), time: stage.querySelector('.lane-time span'),
        ok: stage.querySelector('.lane-ok'), cursor: stage.querySelector('.cursor'), bar: stage.querySelector('.lane-bar i'),
      };
    });
    const bar = (L, v) => { L.bar.style.transform = `scaleX(${Math.min(v, 3) / 3})`; };
    const home = (L) => { const a = L.stage.getBoundingClientRect(); moveTo(L.cursor, a.width * 0.5, a.height * 0.1); };
    const finish = (L) => {
      L.hand.setAttribute('transform', `rotate(${L.t * 360})`);
      L.time.textContent = L.t.toFixed(2);
      bar(L, L.t);
      place(L.stage, L.cursor, L.ok, 0.5, 0.6);
      L.lane.classList.add('done');
    };
    const go = () => {
      const my = ++R.token;
      lanes.forEach((L) => { L.lane.classList.remove('done'); L.hand.setAttribute('transform', 'rotate(0)'); L.time.textContent = '0.00'; bar(L, 0); home(L); L.fin = false; });
      if (reduce) { lanes.forEach(finish); return; }
      let elapsed = 0, last = performance.now();
      const frame = (now) => {
        if (my !== R.token) return;
        if (R.active()) elapsed += Math.min(now - last, 100) / 1000;
        last = now;
        let left = 0;
        lanes.forEach((L) => {
          if (L.fin) return;
          if (elapsed >= L.t) { L.fin = true; L.hand.setAttribute('transform', `rotate(${L.t * 360})`); L.time.textContent = L.t.toFixed(2); bar(L, L.t); place(L.stage, L.cursor, L.ok, 0.5, 0.6); setTimeout(() => L.lane.classList.add('done'), 160); return; }
          left++;
          L.hand.setAttribute('transform', `rotate(${elapsed * 360})`);
          L.time.textContent = elapsed.toFixed(2);
          bar(L, elapsed);
        });
        if (left) requestAnimationFrame(frame);
      };
      requestAnimationFrame(frame);
    };
    btn.hidden = false;
    btn.addEventListener('click', go);
    lanes.forEach(home);
    if (reduce) { go(); return; }
    let started = false;
    if (io) new IntersectionObserver(([e]) => { if (e.isIntersecting && !started) { started = true; setTimeout(go, 250); } }, { threshold: 0.6 }).observe(lanesEl);
    else go();
  };

  /* ---------- Privacy flow ---------- */
  const flow = () => {
    const fig = $('flow');
    if (!fig) return;
    const seg = fig.querySelector('.seg'), cap = $('flow-cap');
    const caps = {
      cloud: 'Pictures of your screen go to one place: the provider you picked, using your key.',
      local: 'Pictures of your screen stay on your own machines. Nothing leaves the house.',
    };
    const set = (mode) => {
      fig.dataset.mode = mode;
      cap.textContent = caps[mode];
      seg.querySelectorAll('button').forEach((b) => b.setAttribute('aria-pressed', String(b.dataset.mode === mode)));
    };
    seg.hidden = false;
    const R = runner(fig);
    let touched = false;
    seg.addEventListener('click', (e) => { const b = e.target.closest('button'); if (b) { touched = true; R.token++; set(b.dataset.mode); } });
    if (reduce) return;
    const auto = async () => {
      const my = ++R.token;
      while (!touched && my === R.token) {
        await R.wait(4200);
        if (touched || my !== R.token) return;
        set(fig.dataset.mode === 'cloud' ? 'local' : 'cloud');
      }
    };
    auto();
  };

  /* ---------- Section dial ---------- */
  const dialnav = () => {
    const nav = $('dialnav'), btn = $('dialnav-btn'), list = $('dialnav-list'), hand = $('dn-hand'), ticksG = $('dn-ticks');
    if (!nav) return;
    const secs = [{ id: 'top', name: 'Top', el: document.body }, ...[...document.querySelectorAll('section[data-name]')].map((el) => ({ id: el.id, name: el.dataset.name, el }))];
    const links = secs.map((s) => {
      const li = document.createElement('li');
      const a = document.createElement('a');
      a.href = `#${s.id}`; a.textContent = s.name;
      a.addEventListener('click', () => close());
      li.append(a); list.append(li);
      return a;
    });
    const ticks = secs.map(() => {
      const l = document.createElementNS('http://www.w3.org/2000/svg', 'line');
      l.setAttribute('class', 'dn-tick'); l.setAttribute('x1', '0'); l.setAttribute('y1', '-15.5'); l.setAttribute('x2', '0'); l.setAttribute('y2', '-12');
      ticksG.append(l);
      return l;
    });
    const MAX = 330; // leave a gap at twelve so the end doesn't look like the start
    let tops = [];
    const measure = () => {
      const total = Math.max(1, document.documentElement.scrollHeight - innerHeight);
      tops = secs.map((s, i) => (i === 0 ? 0 : s.el.getBoundingClientRect().top + scrollY - innerHeight * 0.3));
      ticks.forEach((t, i) => t.setAttribute('transform', `rotate(${Math.min(1, Math.max(0, tops[i] / total)) * MAX})`));
    };
    const close = () => { nav.classList.remove('open'); btn.setAttribute('aria-expanded', 'false'); };
    btn.addEventListener('click', () => { const o = !nav.classList.contains('open'); nav.classList.toggle('open', o); btn.setAttribute('aria-expanded', String(o)); });
    nav.addEventListener('keydown', (e) => { if (e.key === 'Escape') { close(); btn.focus(); } });
    document.addEventListener('click', (e) => { if (!nav.contains(e.target)) close(); });
    let queued = false;
    const update = () => {
      queued = false;
      const total = Math.max(1, document.documentElement.scrollHeight - innerHeight);
      const p = Math.min(1, scrollY / total);
      hand.setAttribute('transform', `rotate(${p * MAX})`);
      let cur = 0;
      tops.forEach((t, i) => { if (scrollY >= t) cur = i; });
      links.forEach((a, i) => (i === cur ? a.setAttribute('aria-current', 'true') : a.removeAttribute('aria-current')));
      ticks.forEach((t, i) => t.classList.toggle('on', i <= cur));
      nav.classList.toggle('away', scrollY < innerHeight * 0.5 && !nav.classList.contains('open'));
    };
    const onScroll = () => { if (!queued) { queued = true; requestAnimationFrame(update); } };
    nav.hidden = false;
    measure(); update();
    addEventListener('scroll', onScroll, { passive: true });
    addEventListener('resize', () => { measure(); onScroll(); });
    addEventListener('load', () => { measure(); onScroll(); });
  };

  /* ---------- Pause everything ---------- */
  const motion = $('motion');
  if (motion && !reduce) {
    motion.hidden = false;
    motion.addEventListener('click', () => {
      pausedAll = !pausedAll;
      root.classList.toggle('paused-all', pausedAll);
      motion.setAttribute('aria-pressed', String(pausedAll));
      motion.textContent = pausedAll ? 'Play animations' : 'Pause animations';
      if (!pausedAll) setClock();
    });
  }

  heroDemo();
  asker();
  scene();
  race();
  flow();
  dialnav();
})();
