/* ============================================================
   字幕引擎 v2
   - 一行一句，从嘴边浮现；新句出现时旧句整体下滑，越往下越淡
   - 位移全部走 transform:translate3d（合成层，不触发布局回流）
   - 逐字出现用 CSS transition 完成，JS 只在"到点"时写一次终值
   ============================================================ */
(function () {
  if (window.__speechBooted) return;
  window.__speechBooted = true;

  var CHAR_STAGGER = 40;   // 每个字出现的间隔(ms)
  var MAX_LINES    = 8;    // 同屏最多 8 行历史

  var layer = document.getElementById('speech');
  var mouthEl = document.getElementById('mouth');   // 兼容旧版，可不存在

  var lastText = '';
  var lines = [];
  var cur = null;
  var anchorY = 0;         // 全屏唯一锚点：所有行共用，绝不逐行重算
  var anchorDone = false;

  function fsPx() {
    var v = getComputedStyle(document.body).getPropertyValue('--fs');
    var n = parseFloat(v);
    return (n && n > 4) ? n : 20;
  }
  function gapPx() { return Math.round(fsPx() * 0.62); }
  function ringMode() { return !!(window.AvatarAPI && window.AvatarAPI.ringMode); }

  function measureAnchor() {
    var H = window.innerHeight;
    if (ringMode()) {
      anchorY = Math.round(H * 0.43);
      anchorDone = true;
      return;
    }
    var isModel = (window.L2DBridge && window.L2DBridge.active && window.L2DBridge.active())
               || (window.VRM && window.VRM.active && window.VRM.active());
    // 图片 / 精灵静态主题：锚点固定在屏幕下方，不随图片高度被顶到屏幕外导致整行被回收
    if (!isModel) {
      anchorY = Math.round(H * 0.70);
      anchorDone = true;
      return;
    }
    var f = document.getElementById('face') || mouthEl;
    if (!f) { anchorY = H * 0.52; anchorDone = true; return; }
    var r = f.getBoundingClientRect();
    // Live2D/VRM 主题：字幕允许压在画面下缘（水面一带），给人物腾出更大的版面
    anchorY = r.bottom + Math.round(fsPx() * -1.15);
    anchorDone = true;
  }

  /* 生成一行：拆字、量一次高、先压在嘴边、整体不可见 */
  function makeLine(text) {
    var el = document.createElement('div');
    el.className = 'line';
    var spans = [];
    var frag = document.createDocumentFragment();
    var seg = text.match(/[A-Za-z0-9'’\-]+|\s+|[\s\S]/g) || [];
    for (var i = 0; i < seg.length; i++) {
      var raw = seg[i];
      var s = document.createElement('span');
      if (/^\s+$/.test(raw)) { s.className = 'sp'; s.textContent = ' '; }
      else { s.className = 'ch'; s.textContent = raw; spans.push(s); }
      frag.appendChild(s);
    }
    el.appendChild(frag);
    layer.appendChild(el);
    var h = el.offsetHeight || 40;
    el.style.top = anchorY + 'px';       // 所有行共用同一个锚点
    el.style.transform = 'translate3d(0,0,0)';
    el.style.opacity = '0';
    return { el: el, h: h, ty: 0, y: 0, chars: spans, gate: 0, state: 'in', outAt: 0 };
  }

  function relayout() {
    var gap = gapPx();
    var off = 0;
    for (var i = lines.length - 1; i >= 0; i--) {
      lines[i].ty = off;
      off += lines[i].h + gap;
    }
    /* 只有被推出屏幕底部的老句子才回收，其余一直留在画面里 */
    var H = window.innerHeight;
    while (lines.length && (lines.length > MAX_LINES ||
           anchorY + lines[0].ty + lines[0].h > H - 24)) {
      var gone = lines.shift();
      if (gone.el.parentNode) gone.el.parentNode.removeChild(gone.el);
    }
  }

  /* 越旧越淡：每退一行衰减三成，到第 8 行基本只剩影子 */
  function depthAlpha(idx, n) {
    var d = (n - 1) - idx;          // 0 = 最新一行
    if (d === 0) return 1;
    return Math.pow(0.70, d);
  }

  function onNewText(text, t) {
    if (!anchorDone) measureAnchor();
    var l = makeLine(text);
    l.t0 = t;
    lines.push(l);
    cur = l;
    while (lines.length > MAX_LINES) {
      var old = lines.shift();
      if (old.el.parentNode) old.el.parentNode.removeChild(old.el);
    }
    relayout();
    l.el.style.opacity = '1';
  }

  function frame() {
    var t = performance.now();
    var text = (window.AvatarAPI && window.AvatarAPI.caption) || '';

    if (text && text !== lastText) { lastText = text; onNewText(text, t); }

    var n = lines.length;
    for (var i = 0; i < n; i++) {
      var l = lines[i];

      var dy = l.ty - l.y;
      if (dy > 0.4 || dy < -0.4) {
        l.y += dy * 0.16;
        l.el.style.transform = 'translate3d(0,' + l.y.toFixed(1) + 'px,0)';
      } else if (dy !== 0) {
        l.y = l.ty;
        l.el.style.transform = 'translate3d(0,' + l.y.toFixed(1) + 'px,0)';
      }

      /* 逐字点亮：到点写一次终值，中间帧交给 CSS transition */
      while (l.state !== 'out' && l.gate < l.chars.length &&
             t >= l.t0 + l.gate * CHAR_STAGGER) {
        var c = l.chars[l.gate];
        c.style.opacity = '1';
        c.style.transform = ringMode() ? 'translate3d(0,0,0) scale(1)' : 'translate3d(0,0,0)';
        l.gate++;
      }

      if (l.state !== 'out') l.el.style.opacity = String(depthAlpha(i, n));
    }

    /* 不再自动淡出：说完就静在那儿，往下滚动的历史越攒越多 */

    requestAnimationFrame(frame);
  }

  measureAnchor();
  requestAnimationFrame(frame);

  /* 内置字体是异步加载的，加载完度量会变，重排一次免得错位 */
  if (document.fonts && document.fonts.ready) {
    document.fonts.ready.then(function () { setTimeout(window.__speechRefresh, 60); });
  }

  /* 字号 / 字体 / 颜色变了，重算锚点与行距，已存在的行原地重排 */
  window.__speechRefresh = function () {
    var keep = anchorY;
    measureAnchor();
    /* 字体换了 / 字号换了，行高会变，必须重量一次，否则会叠 */
    for (var i = 0; i < lines.length; i++) {
      lines[i].h = lines[i].el.offsetHeight || lines[i].h;
      lines[i].el.style.top = anchorY + 'px';
    }
    relayout();
  };

  window.addEventListener('resize', function () {
    anchorDone = false;
    lines.forEach(function (l) { if (l.el.parentNode) l.el.parentNode.removeChild(l.el); });
    lines = []; cur = null; lastText = '';
  });
})();
