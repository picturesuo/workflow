var stage = document.querySelector('.stage');
var capsule = document.getElementById('capsule');
var still = window.matchMedia('(prefers-reduced-motion: reduce)');

// The capsule floats over the whole page in viewport coordinates. It starts
// on the colored stage, wanders between random spots in the window, easing
// toward each like a spring, and can be dragged anywhere as it can in the
// app. With reduced motion it rests in the window's lower right corner and
// only moves when dragged.
var pos = { x: 0, y: 0 };
var vel = { x: 0, y: 0 };
var target = { x: 0, y: 0 };
var dragging = null;
var resumeAt = 0;
var visible = !document.hidden;

function bounds() {
  return {
    w: Math.max(0, document.documentElement.clientWidth - capsule.offsetWidth),
    h: Math.max(0, window.innerHeight - capsule.offsetHeight)
  };
}
function start() {
  if (still.matches) {
    var b = bounds();
    return { x: Math.max(0, b.w - 24), y: Math.max(0, b.h - 24) };
  }
  var r = stage.getBoundingClientRect();
  return { x: r.left + (r.width - capsule.offsetWidth) / 2, y: r.top + (r.height - capsule.offsetHeight) / 2 };
}
function pickTarget() {
  var b = bounds();
  // Keep a margin so the glass never hugs the window's edge.
  target.x = b.w * (0.04 + Math.random() * 0.92);
  target.y = b.h * (0.08 + Math.random() * 0.84);
}
function place() {
  capsule.style.transform = 'translate(' + pos.x.toFixed(1) + 'px,' + pos.y.toFixed(1) + 'px)';
}

pos = start();
target = { x: pos.x, y: pos.y };
place();
if (!still.matches) pickTarget();

var last = performance.now();
function tick(now) {
  var dt = Math.min(0.05, (now - last) / 1000);
  last = now;
  if (visible && !dragging && !still.matches && now >= resumeAt) {
    var dx = target.x - pos.x, dy = target.y - pos.y;
    // A slightly underdamped spring (stiffness 3 per s², damping 2.8 per s):
    // it glides in, overshoots a touch and settles, then heads somewhere new.
    vel.x += (dx * 3 - vel.x * 2.8) * dt;
    vel.y += (dy * 3 - vel.y * 2.8) * dt;
    pos.x += vel.x * dt;
    pos.y += vel.y * dt;
    if (Math.abs(dx) < 12 && Math.abs(dy) < 12) pickTarget();
    place();
  }
  requestAnimationFrame(tick);
}
requestAnimationFrame(tick);

document.addEventListener('visibilitychange', function () { visible = !document.hidden; });
window.addEventListener('resize', function () {
  var b = bounds();
  pos.x = Math.min(pos.x, b.w); pos.y = Math.min(pos.y, b.h);
  place();
  // The old target and the speed toward it may lie beyond the smaller window,
  // so drop both or the spring carries the capsule out of view.
  vel.x = vel.y = 0;
  if (!still.matches) pickTarget();
});

// The waveform and clock run like the app's while it listens: nine recent
// levels, newest on the right, pushed 20 times a second with the meter's
// fast rise and slow fall (InputLevelMeter.swift), over a made-up voice of
// syllables and pauses. With reduced motion the bars hold one still shape.
var bars = capsule.querySelectorAll('.wave b');
var clock = capsule.querySelector('.clock');
var levels = [];
var level = 0, syllable = 0, startedAt = performance.now();
for (var i = 0; i < bars.length; i++) levels.push(0);
function draw() {
  for (var i = 0; i < bars.length; i++) bars[i].style.height = (2 + 10 * levels[i]).toFixed(1) + 'px';
}
function listen() {
  if (still.matches || !visible) return;
  if (--syllable <= 0) syllable = 2 + Math.floor(Math.random() * 5);
  var sample = Math.random() < 0.12 ? 0 : syllable > 2 ? 0.45 + Math.random() * 0.55 : 0.1 + Math.random() * 0.25;
  level += (sample - level) * (sample > level ? 0.65 : 0.3);
  levels.shift(); levels.push(level);
  draw();
  var s = Math.floor((performance.now() - startedAt) / 1000);
  clock.textContent = Math.floor(s / 60) + ':' + ('0' + s % 60).slice(-2);
}
if (still.matches) { levels = [0.2, 0.45, 0.7, 0.5, 0.85, 0.6, 0.35, 0.65, 0.4]; draw(); clock.textContent = '0:04'; }
setInterval(listen, 50);

capsule.addEventListener('pointerdown', function (e) {
  // Without this the browser may start a native drag of the page beneath
  // and cancel the pointer a few moves in, dropping the capsule mid-drag.
  e.preventDefault();
  capsule.setPointerCapture(e.pointerId);
  capsule.classList.add('dragging');
  dragging = { dx: e.clientX - pos.x, dy: e.clientY - pos.y };
  vel.x = vel.y = 0;
});
capsule.addEventListener('pointermove', function (e) {
  if (!dragging) return;
  var b = bounds();
  pos.x = Math.min(b.w, Math.max(0, e.clientX - dragging.dx));
  pos.y = Math.min(b.h, Math.max(0, e.clientY - dragging.dy));
  place();
});
function release() {
  if (!dragging) return;
  dragging = null;
  capsule.classList.remove('dragging');
  // Let it sit where it was dropped for a moment before wandering again.
  resumeAt = performance.now() + 1500;
  pickTarget();
}
capsule.addEventListener('pointerup', release);
capsule.addEventListener('pointercancel', release);

// The swatches tint the glass the way the app's Capsule color look does: a
// 30% wash inside the glass of the picked color's tone at relative luminance
// 0.16 (CapsuleTone in CapsuleColor.swift), which each data-tint holds.
document.querySelectorAll('.swatches button').forEach(function (button) {
  button.addEventListener('click', function () {
    document.querySelectorAll('.swatches button').forEach(function (b) {
      b.setAttribute('aria-pressed', String(b === button));
    });
    var tint = button.dataset.tint;
    capsule.style.setProperty('--tint', tint ? tint + '4d' : 'transparent');
    capsule.classList.toggle('washed', !!tint);
  });
});

var copy = document.getElementById('copy');
if (copy) copy.addEventListener('click', function () {
  navigator.clipboard.writeText(document.getElementById('brew-line').textContent).then(function () {
    copy.textContent = 'Copied';
    setTimeout(function () { copy.textContent = 'Copy'; }, 1600);
  });
});
