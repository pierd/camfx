// Fireworks: rockets rise from the bottom and burst into falling, fading sparks.

var LAUNCH = 0.55, BURST = 1.8, GRAVITY = 160, DRAG = 1.6;

function start(m) {
  m.bursts = [];
  for (var i = 0; i < Math.round(m.params.bursts); i++) {
    var x = random(m.width * 0.12, m.width * 0.88), y = random(m.height * 0.12, m.height * 0.5);
    var sparks = [];
    for (var k = 0; k < Math.round(m.params.sparks); k++) {
      var angle = random(0, Math.PI * 2), speed = random(120, 340);
      sparks.push({ vx: Math.cos(angle) * speed, vy: Math.sin(angle) * speed });
    }
    m.bursts.push({
      x: x, y: y, launchX: x + random(-60, 60),
      start: i * (2.6 / Math.max(1, m.params.bursts)) + random(0, 0.15),
      color: 'hsl(' + Math.round(random(0, 360)) + ', 100%, 60%)',
      sparks: sparks,
    });
  }
}

function frame(g, t, m) {
  g.globalCompositeOperation = 'lighter';
  for (var i = 0; i < m.bursts.length; i++) {
    var b = m.bursts[i], tb = t - b.start;
    if (tb < 0) continue;
    if (tb < LAUNCH) {
      // The rocket rising, with a short glowing tail.
      var p = 1 - Math.pow(1 - tb / LAUNCH, 2);
      var rx = lerp(b.launchX, b.x, p), ry = lerp(m.height, b.y, p);
      g.globalAlpha = 0.9;
      g.fillStyle = '#ffe6b3';
      g.beginPath(); g.arc(rx, ry, 3, 0, Math.PI * 2); g.fill();
      g.globalAlpha = 0.35;
      g.fillStyle = '#ffb34d';
      g.beginPath(); g.ellipse(rx, ry + 13, 2, 9, 0, 0, Math.PI * 2); g.fill();
      continue;
    }
    var tau = tb - LAUNCH;
    if (tau >= BURST) continue;
    var fade = 1 - tau / BURST;
    g.fillStyle = b.color;
    for (var k = 0; k < b.sparks.length; k++) {
      var v = b.sparks[k];
      g.globalAlpha = fade * (0.75 + 0.25 * Math.sin(k * 1.7 + tau * 30));
      // Each spark leaves a short trail of smaller dots.
      var trail = [[0, 3.2], [0.05, 2.2], [0.1, 1.4]];
      for (var j = 0; j < 3; j++) {
        var tt = Math.max(0, tau - trail[j][0]);
        var d = (1 - Math.exp(-DRAG * tt)) / DRAG;
        var x = b.x + v.vx * d, y = b.y - v.vy * d + 0.5 * GRAVITY * tt * tt;
        g.beginPath(); g.arc(x, y, trail[j][1], 0, Math.PI * 2); g.fill();
      }
    }
  }
}
