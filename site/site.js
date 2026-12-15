// Second Hand site: the clock shows real local time, and the demo loops.
// Both stop for prefers-reduced-motion and for the Pause button.
(() => {
  const reduce = matchMedia('(prefers-reduced-motion: reduce)');
  const root = document.documentElement;

  // Clock: start each hand's CSS rotation at the current time.
  const now = new Date();
  const s = now.getSeconds() + now.getMilliseconds() / 1000;
  const m = now.getMinutes() * 60 + s;
  const h = (now.getHours() % 12) * 3600 + m;
  root.style.setProperty('--ds', `-${s}s`);
  root.style.setProperty('--dm', `-${m}s`);
  root.style.setProperty('--dh', `-${h}s`);

  const mb = document.getElementById('mbtime');
  if (mb) mb.textContent = now.toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' });

  // Demo
  const screen = document.getElementById('screen');
  if (!screen) return;
  const $ = (id) => document.getElementById(id);
  const agent = $('agent'), user = $('user'), ring = $('ring');
  const log = $('log');
  const note = (text) => { const li = document.createElement('li'); li.textContent = text; log.append(li); };
  const task = $('task'), pstate = $('pstate'), say = $('say'), step = $('step');
  const rows = [...screen.querySelectorAll('.row')];
  const originals = rows.map((r) => r.querySelector('.name').textContent);
  const button = $('motion');
  const ask = 'Rename these photos by the date they were taken.';

  let paused = false;
  let token = 0;

  // A wait that stands still while the demo is paused.
  const wait = (ms) => new Promise((resolve) => {
    let start = performance.now();
    let spent = 0;
    const loop = () => {
      const t = performance.now();
      if (!paused) spent += t - start;
      start = t;
      if (spent >= ms) resolve(); else requestAnimationFrame(loop);
    };
    requestAnimationFrame(loop);
  });

  const place = (el, target, dx = 0.35, dy = 0.5) => {
    const a = screen.getBoundingClientRect();
    const b = target.getBoundingClientRect();
    const x = b.left - a.left + b.width * dx;
    const y = b.top - a.top + b.height * dy;
    el.style.setProperty('--x', `${x}px`);
    el.style.setProperty('--y', `${y}px`);
    return [x, y];
  };
  // Point just past the end of an element's text, so the cursor never covers it.
  const placeAfterText = (el, target) => {
    const range = document.createRange();
    range.selectNodeContents(target);
    const a = screen.getBoundingClientRect();
    const b = range.getBoundingClientRect();
    const x = b.right - a.left + b.width * 0.2 + 4;
    const y = b.top - a.top + b.height * 0.5;
    el.style.setProperty('--x', `${x}px`);
    el.style.setProperty('--y', `${y}px`);
    return [x, y];
  };
  const click = (x, y) => {
    ring.style.setProperty('--rt', 'none');
    ring.style.left = `${x}px`;
    ring.style.top = `${y}px`;
    ring.classList.remove('go');
    void ring.offsetWidth;
    ring.classList.add('go');
  };
  const caption = (n, text) => {
    [...step.children].forEach((t, i) => t.classList.toggle('on', i < n));
    say.textContent = text;
  };
  const setState = (st, label) => { screen.dataset.state = st; pstate.textContent = label; };

  const reset = () => {
    rows.forEach((r, i) => { r.classList.remove('sel'); r.querySelector('.name').textContent = originals[i]; });
    task.textContent = '';
    log.textContent = '';
    user.style.opacity = '0';
    setState('idle', 'Ready');
    const a = screen.getBoundingClientRect();
    agent.style.setProperty('--x', `${a.width * 0.8}px`);
    agent.style.setProperty('--y', `${a.height * 0.72}px`);
    user.style.setProperty('--x', `${a.width * 0.98}px`);
    user.style.setProperty('--y', `${a.height * 1.05}px`);
  };

  const type = async (el, text, per, my) => {
    for (const ch of text) {
      if (my !== token) return;
      el.textContent += ch;
      await wait(per);
    }
  };

  const rename = async (i, my) => {
    const row = rows[i];
    const name = row.querySelector('.name');
    rows.forEach((r) => r.classList.remove('sel'));
    const [x, y] = placeAfterText(agent, name);
    await wait(950);
    if (my !== token) return;
    click(x, y);
    row.classList.add('sel');
    await wait(450);
    name.textContent = '';
    await type(name, `${row.dataset.date}.jpg`, 55, my);
    if (my === token) note(`Renamed ${originals[i]}`);
  };

  const run = async () => {
    const my = ++token;
    reset();
    await wait(600);
    caption(1, 'You type the job and press Return.');
    await type(task, ask, 32, my);
    await wait(700);
    if (my !== token) return;
    setState('working', 'Working');
    caption(2, 'It looks at your screen.');
    await wait(1500);
    caption(3, 'It reads the date on the first photo.');
    place(agent, rows[0].querySelector('.date'), 0.5);
    await wait(1700);
    if (my !== token) return;
    caption(4, 'It renames it.');
    await rename(0, my);
    await wait(700);
    if (my !== token) return;
    caption(5, 'Then the next one.');
    await rename(1, my);
    await wait(500);
    if (my !== token) return;
    placeAfterText(agent, rows[2].querySelector('.name'));
    await wait(600);
    if (my !== token) return;
    user.style.opacity = '1';
    place(user, rows[3].querySelector('.date'), 0.6);
    await wait(500);
    setState('paused', 'Paused');
    note('Paused: you moved the mouse');
    caption(6, 'You moved the mouse, so it paused and is waiting for you.');
    await wait(4200);
    if (my !== token) return;
    run();
  };

  const showStatic = () => {
    token++;
    reset();
    task.textContent = ask;
    rows[0].querySelector('.name').textContent = `${rows[0].dataset.date}.jpg`;
    rows[1].querySelector('.name').textContent = `${rows[1].dataset.date}.jpg`;
    rows[1].classList.add('sel');
    note(`Renamed ${originals[0]}`); note(`Renamed ${originals[1]}`); note('Paused: you moved the mouse');
    placeAfterText(agent, rows[1].querySelector('.name'));
    user.style.opacity = '1';
    place(user, rows[3].querySelector('.date'), 0.6);
    setState('paused', 'Paused');
    caption(6, 'You moved the mouse, so it paused and is waiting for you.');
  };

  const setPaused = (p) => {
    paused = p;
    root.classList.toggle('paused', p);
    button.setAttribute('aria-pressed', String(p));
    button.textContent = p ? 'Play animation' : 'Pause animation';
  };

  const start = () => {
    if (reduce.matches) { button.hidden = true; showStatic(); }
    else { button.hidden = false; setPaused(false); run(); }
  };

  button.addEventListener('click', () => setPaused(!paused));
  reduce.addEventListener('change', start);
  addEventListener('resize', () => { if (reduce.matches) showStatic(); });
  start();
})();
