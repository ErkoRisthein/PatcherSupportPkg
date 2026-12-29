const info = document.getElementById('info');
function showFailure(title, reason) {
  document.querySelector('canvas').style.display = 'none'; info.style.display = 'none';
  const fail = document.getElementById('fail'); fail.style.display = 'flex';
  fail.innerHTML = `<div class="big">${title}</div><div class="why"></div>`; fail.querySelector('.why').textContent = reason;
  document.title = 'failed: ' + title;
}
function framesPerSecond(show) {  // calls show(fps) twice a second
  let frames = 0, since = performance.now();
  return () => { frames++; const now = performance.now(); if (now - since > 500) { show(Math.round(frames * 1000 / (now - since))); frames = 0; since = now; } };
}
function sizeToWindow(canvas) { canvas.width = innerWidth * devicePixelRatio; canvas.height = innerHeight * devicePixelRatio; }
