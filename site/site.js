// The capsule's glide distance depends on the stage's width, which CSS
// keyframes cannot read, so it is passed in as --stage-w.
var stage = document.querySelector('.stage');
var capsule = document.getElementById('capsule');
function measure() { stage.style.setProperty('--stage-w', stage.clientWidth + 'px'); }
measure();
window.addEventListener('resize', measure);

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
