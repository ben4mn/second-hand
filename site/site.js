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
  /* ---------- Recordings: play while on screen ---------- */
  const clips = [...document.querySelectorAll('.clip')];
  // Playing by itself, a clip needs no control bar: click it to pause or play.
  if (io && !reduce) clips.forEach((v) => {
    v.controls = false;
    v.addEventListener('click', () => { if (v.paused) v.play().catch(() => {}); else v.pause(); });
  });
  const playClips = () => clips.forEach((v) => {
    if (v.dataset.seen && !pausedAll && !reduce) v.play().catch(() => {}); else v.pause();
  });
  if (clips.length && io && !reduce) {
    const seen = new IntersectionObserver((es) => {
      es.forEach((e) => { if (e.isIntersecting) e.target.dataset.seen = '1'; else delete e.target.dataset.seen; });
      playClips();
    }, { threshold: 0.4 });
    clips.forEach((v) => seen.observe(v));
  }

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
        <p class="lane-time"><span>0.0</span><small>s</small></p><span class="lane-ok">OK</span><span class="lane-bar"><i></i></span>
        <svg class="cursor agent" viewBox="0 0 16 22"><path d="M1 1v17l4.5-4.2 3 6.7 2.6-1.2-3-6.6H14z" stroke-width="1.3" stroke-linejoin="round"/></svg>`;
      lane.append(stage);
      const t = parseFloat(lane.dataset.t);
      const sr = document.createElement('span');
      sr.className = 'sr-only';
      sr.textContent = `: first move after about ${t} seconds`;
      lane.querySelector('.lane-name').append(sr);
      return {
        lane, stage, t,
        hand: stage.querySelector('.ld-hand'), time: stage.querySelector('.lane-time span'),
        ok: stage.querySelector('.lane-ok'), cursor: stage.querySelector('.cursor'), bar: stage.querySelector('.lane-bar i'),
      };
    });
    const bar = (L, v) => { L.bar.style.transform = `scaleX(${Math.min(v / L.t, 1)})`; };
    const home = (L) => { const a = L.stage.getBoundingClientRect(); moveTo(L.cursor, a.width * 0.5, a.height * 0.1); };
    const finish = (L) => {
      L.hand.setAttribute('transform', `rotate(${L.t * 360})`);
      L.time.textContent = L.t.toFixed(1);
      bar(L, L.t);
      place(L.stage, L.cursor, L.ok, 0.5, 0.6);
      L.lane.classList.add('done');
    };
    const go = () => {
      const my = ++R.token;
      lanes.forEach((L) => { L.lane.classList.remove('done'); L.hand.setAttribute('transform', 'rotate(0)'); L.time.textContent = '0.0'; bar(L, 0); home(L); L.fin = false; });
      if (reduce) { lanes.forEach(finish); return; }
      let elapsed = 0, last = performance.now();
      const frame = (now) => {
        if (my !== R.token) return;
        if (R.active()) elapsed += Math.min(now - last, 100) / 1000;
        last = now;
        let left = 0;
        lanes.forEach((L) => {
          if (L.fin) return;
          if (elapsed >= L.t) { L.fin = true; L.hand.setAttribute('transform', `rotate(${L.t * 360})`); L.time.textContent = L.t.toFixed(1); bar(L, L.t); place(L.stage, L.cursor, L.ok, 0.5, 0.6); setTimeout(() => L.lane.classList.add('done'), 160); return; }
          left++;
          L.hand.setAttribute('transform', `rotate(${elapsed * 360})`);
          L.time.textContent = elapsed.toFixed(1);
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
      local: 'Pictures of your screen stay on your own machines. Local models are still experimental.',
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
      playClips();
      if (!pausedAll) setClock();
    });
  }

  race();
  flow();
  dialnav();
})();
