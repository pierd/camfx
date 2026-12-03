// Confetti: paper pieces fall, sway and tumble (the flip is faked by squashing their width).

function start(m) {
  m.pieces = [];
  for (var i = 0; i < Math.round(m.params.pieces); i++) {
    m.pieces.push({
      x: random(0, m.width), speed: random(160, 320), delay: random(0, 1.5),
      sway: random(10, 40), swayRate: random(1.5, 4), phase: random(0, 6.28),
      spin: random(-8, 8), w: random(8, 13), h: random(12, 20),
      color: 'hsl(' + Math.round(random(0, 360)) + ', 75%, 62%)',
    });
  }
}

function frame(g, t, m) {
  g.globalAlpha = t > m.duration - 0.7 ? (m.duration - t) / 0.7 : 1;
  for (var i = 0; i < m.pieces.length; i++) {
    var p = m.pieces[i], tp = t - p.delay;
    if (tp <= 0) continue;
    var y = -20 + p.speed * tp;
    if (y > m.height + 30) continue;
    g.save();
    g.translate(p.x + p.sway * Math.sin(p.swayRate * tp + p.phase), y);
    g.rotate(p.spin * tp);
    g.scale(Math.abs(Math.cos(tp * 3 + p.phase)) * 0.8 + 0.2, 1);
    g.fillStyle = p.color;
    g.fillRect(-p.w / 2, -p.h / 2, p.w, p.h);
    g.restore();
  }
}
