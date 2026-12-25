var stage = document.querySelector('.stage');
var capsule = document.getElementById('capsule');
var still = window.matchMedia('(prefers-reduced-motion: reduce)');

// The capsule floats in viewport coordinates. On its own it slides slowly
// back and forth across the colored stage and scrolls away with it. Dragged,
// it stays wherever it is dropped, over any part of the page, until a
// double-click sends it back to the stage, as a double-click sends the app's
// capsule back to the top of the screen. On a touch screen letting go sends
// it back. With reduced motion it rests in the stage's
// middle and only moves when dragged.
var PASS_SECONDS = 7;
var pos = { x: 0, y: 0 };
var mode = 'track';
var dragging = null;
var returning = false;
var phase = 0;
var visible = !document.hidden;
var pausedAt = null;
var touch = window.matchMedia('(hover: none) and (pointer: coarse)');

function bounds() {
  return {
    w: Math.max(0, document.documentElement.clientWidth - capsule.offsetWidth),
    h: Math.max(0, window.innerHeight - capsule.offsetHeight)
  };
}
function trackPoint() {
  var r = stage.getBoundingClientRect();
  var margin = Math.min(24, r.width * 0.05);
  var lo = r.left + margin, hi = r.right - margin - capsule.offsetWidth;
  var t = still.matches ? 0.5 : 0.5 - 0.5 * Math.cos(phase);
  return { x: lo + (hi - lo) * t, y: r.top + (r.height - capsule.offsetHeight) / 2 };
}
function place() {
  capsule.style.transform = 'translate(' + pos.x.toFixed(1) + 'px,' + pos.y.toFixed(1) + 'px)';
}

pos = trackPoint();
place();

var last = performance.now();
function tick(now) {
  var dt = Math.min(0.05, (now - last) / 1000);
  last = now;
  if (visible && mode === 'track') {
    if (!still.matches && pausedAt === null) phase += dt * Math.PI / PASS_SECONDS;
    var p = trackPoint();
    if (returning) {
      // Glide back from where it was dropped instead of jumping.
      var k = Math.min(1, dt * 6);
      pos.x += (p.x - pos.x) * k;
      pos.y += (p.y - pos.y) * k;
      if (Math.abs(p.x - pos.x) < 1 && Math.abs(p.y - pos.y) < 1) returning = false;
    } else {
      pos = p;
    }
    place();
  }
  requestAnimationFrame(tick);
}
requestAnimationFrame(tick);

document.addEventListener('visibilitychange', function () { visible = !document.hidden; });
window.addEventListener('resize', function () {
  if (mode !== 'placed') return;
  var b = bounds();
  pos.x = Math.min(pos.x, b.w); pos.y = Math.min(pos.y, b.h);
  place();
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
  if (still.matches || !visible || pausedAt !== null) return;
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

// Pause stops the slide, the bars and the clock; Play carries on from there.
var pause = document.getElementById('pause');
pause.addEventListener('click', function () {
  if (pausedAt === null) pausedAt = performance.now();
  else { startedAt += performance.now() - pausedAt; pausedAt = null; }
  pause.textContent = pausedAt === null ? 'Pause' : 'Play';
  pause.setAttribute('aria-label', (pausedAt === null ? 'Pause' : 'Play') + ' the moving capsule');
});

capsule.addEventListener('pointerdown', function (e) {
  // Without this the browser may start a native drag of the page beneath
  // and cancel the pointer a few moves in, dropping the capsule mid-drag.
  e.preventDefault();
  capsule.setPointerCapture(e.pointerId);
  capsule.classList.add('dragging');
  mode = 'drag';
  returning = false;
  dragging = { dx: e.clientX - pos.x, dy: e.clientY - pos.y };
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
  mode = 'placed';
  // On a phone the capsule would stay over the text, so letting go sends it back.
  if (touch.matches) sendBack();
}
function sendBack() {
  mode = 'track';
  returning = true;
}
capsule.addEventListener('pointerup', release);
capsule.addEventListener('pointercancel', function () { release(); sendBack(); });
capsule.addEventListener('dblclick', sendBack);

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
  });
});

var copy = document.getElementById('copy');
if (copy) copy.addEventListener('click', function () {
  navigator.clipboard.writeText(document.getElementById('brew-line').textContent).then(function () {
    copy.textContent = 'Copied';
    setTimeout(function () { copy.textContent = 'Copy'; }, 1600);
  });
});
