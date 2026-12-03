// Emoji Rain: m.text holds the emoji to use, separated by spaces.

function start(m) {
  var choices = m.text.split(/\s+/).filter(Boolean);
  if (!choices.length) choices = ['🎉'];
  m.drops = [];
  for (var i = 0; i < Math.round(m.params.count); i++) {
    m.drops.push({
      emoji: random(choices), x: random(0, m.width), delay: random(0, m.duration - 2.2),
      speed: random(220, 420), scale: random(0.6, 1.4), spin: random(-3, 3),
      sway: random(10, 50), swayRate: random(1, 3), phase: random(0, 6.28),
    });
  }
}

function frame(g, t, m) {
  g.font = m.params.size + 'px sans-serif';
  g.textAlign = 'center';
  g.textBaseline = 'middle';
  for (var i = 0; i < m.drops.length; i++) {
    var d = m.drops[i], td = t - d.delay;
    if (td <= 0) continue;
    var y = -m.params.size + d.speed * td;
    if (y > m.height + m.params.size) continue;
    g.save();
    g.translate(d.x + d.sway * Math.sin(d.swayRate * td + d.phase), y);
    g.rotate(d.spin * td * 0.5);
    g.scale(d.scale, d.scale);
    g.fillText(d.emoji, 0, 0);
    g.restore();
  }
}
