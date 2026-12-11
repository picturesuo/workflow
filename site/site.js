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

capsule.addEventListener('pointerdown', function (e) {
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

// The swatches tint the glass the way the app's Recording capsule color does:
// a 30% wash of the picked color inside the glass.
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
