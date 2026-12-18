/* ==========================================================================
   Live2D 主题桥接层（通用，适配任意 Cubism 4 模型）
   --------------------------------------------------------------------------
   模型本体【不随 APK 打包】，运行时由 Android 端 shouldInterceptRequest
   拦截 https://l2d.local/ 前缀，读取 App 外部目录 files/live2d/<dir>/<file>。
   模型文件缺失时前端自动回落原静态主题。
   注册表：内置模型写在 MODELS；外部注入的模型走 window.__l2dModels。

   通用适配分层：
   1) 标准意图 → 标准参数 ID（公约数），按 Cubism 常规默认范围归一化；
   2) 加载后自动探测模型实际拥有的参数/表情/动作，缺失即走降级链
      参数 → 同类动作 → 微动效 → 静默；
   3) 触屏：视线/头部跟随手指，点头部脸红+挥手，点身体挥手；
   4) 嘴型：优先用 TTS 实时音量包络，无音量输入时回落节奏模拟；
   5) 摄像头跟随：开关默认关闭，开启后仅本机低分辨率取流做粗略跟随，
      画面不上传；无可用关键点模型时不做拟人强驱动。
   ========================================================================== */
window.L2D = (function () {
  var BASE = window.__l2dBase || 'https://l2d.local/';   // 默认由 Java 拦截到外部模型目录

  // 内置模型：目录名 -> model3.json 文件名；内置空壳已移除，模型均来自外部导入注册表 __l2dModels
  var MODELS = {};

  // 标准意图：候选标准 ID 按优先级排列；min/max 取 Cubism 常规默认范围
  var INTENTS = {
    mouthOpen: { ids: ['ParamMouthOpenY'], min: 0, max: 1 },
    eyeX:      { ids: ['ParamEyeBallX'],  min: -1, max: 1 },
    eyeY:      { ids: ['ParamEyeBallY'],  min: -1, max: 1 },
    angleX:    { ids: ['ParamAngleX'],    min: -30, max: 30 },
    angleY:    { ids: ['ParamAngleY'],    min: -30, max: 30 },
    bodyX:     { ids: ['ParamBodyAngleX'], min: -30, max: 30 },
    breath:    { ids: ['ParamBreath'],     min: 0, max: 1 }
  };

  // 情绪 → 表情名关键词（英文 + 中文子串匹配，兼容不同皮套的英文/日文/中文表情命名）
  var MOOD_EXPR = {
    happy:       ['heart', 'smile', 'happy', 'laugh', '爱心', '爱心眼', '星星眼', '眯眼', '笑脸', '星星'],
    laughing:    ['heart', 'smile', 'laugh', '爱心', '爱心眼', '星星眼', '嘴馋'],
    love:        ['heart', 'love', '爱心', '爱心眼', '星星眼', '喜欢'],
    confident:   ['red', 'smile', '星星眼', '爱心'],
    sad:         ['tear', 'sad', 'cry', '哭哭', '嘴哭', '泪'],
    wronged:     ['哭哭', '害羞', '脸红'],
    embarrassed: ['red', 'shy', 'blush', '害羞', '脸红'],
    surprised:   ['sweat', 'surprise', '星星眼', '星星'],
    angry:       ['dark', 'angry', 'rage', '生气', '脸黑'],
    thinking:    ['sweat', 'think', '眯眼', '星星眼'],
    nervous:     ['sweat', 'shy', 'nervous', '紧张', '汗', '害羞'],
    calm:        []
  };

  var app = null, model = null, built = false, loading = false, failed = false;
  var pendingDir = null;
  var self = null;

  // 诊断：记录当前失败阶段与原因，供真机调试读取（对齐 L2D5）
  function recordFail(stage, msg) {
    try { window.__lastModelFail = { bridge: 'l2d', stage: stage, message: String(msg || ''), at: Date.now() }; } catch (e) {}
    console.log('L2D_FAIL[' + stage + '] ' + msg);
  }
  var canvas = null, key = null;
  var currentDir = null;
  var speaking = false, mouthT = 0, mouthN = 0;
  // 能力表：intent 命中的参数；expr 可用表情名（小写->原名称）；motion 分组
  var cap = { intent: {}, expr: {}, motions: [] };

  // 视线 / 身体跟随状态（带阻尼）
  var lookTX = 0, lookTY = 0, lookX = 0, lookY = 0;
  var bodyTarget = 0, bodyX = 0, touchActive = false;

  // 音量包络嘴型
  var envLevel = null, envAt = 0;

  // 摄像头跟随
  var camOn = false, camStream = null, camVideo = null, camCanvas = null,
      camCtx = null, camTimer = null;

  function loadScript(src) {
    return new Promise(function (res, rej) {
      var s = document.createElement('script');
      s.src = src; s.onload = res; s.onerror = rej;
      document.head.appendChild(s);
    });
  }

  function ensureLibs() {
    if (window.PIXI && window.PIXI.live2d) return Promise.resolve();
    return loadScript('l2d/live2dcubismcore.min.js')
      .then(function () { return loadScript('l2d/pixi.min.js'); })
      .then(function () { return loadScript('l2d/cubism4.min.js'); });
  }

  function active() {
    var c = document.getElementById('l2dCv');
    return !!(built && c && c.style.display !== 'none');
  }

  function getCanvas() {
    if (canvas) return canvas;
    canvas = document.getElementById('l2dCv');
    return canvas;
  }

  function modelFileFor(dir) {
    var reg = MODELS[dir] || (window.__l2dModels && window.__l2dModels[dir]);
    if (reg && reg.model) return reg.model;
    if (typeof THEMES !== 'undefined') {
      for (var i = 0; i < THEMES.length; i++) {
        if (THEMES[i].l2d === dir && THEMES[i].model) return THEMES[i].model;
      }
    }
    return dir + '.model3.json';
  }

  // 遍历所有 drawable 顶点，求模型内容的几何包围盒（模型画布空间）；失败返回 null。
  // 基准帧只测一次并缓存，不随动作/表情逐帧重算。
  function measureContentBox() {
    var core = model.internalModel;
    var ids = [];
    try { ids = core.getDrawableIDs ? core.getDrawableIDs() : []; } catch (e) { ids = []; }
    var minX = Infinity, minY = Infinity, maxX = -Infinity, maxY = -Infinity, n = 0;
    for (var i = 0; i < ids.length; i++) {
      var b;
      try { b = core.getDrawableBounds(ids[i]); } catch (e) { continue; }
      if (!b) continue;
      // 兼容两种字段：x/y/width/height 与 x1/y1/x2/y2
      var x0 = b.x != null ? b.x : b.x1, y0 = b.y != null ? b.y : b.y1;
      var x1 = b.width != null ? b.x + b.width : b.x2;
      var y1 = b.height != null ? b.y + b.height : b.y2;
      if (x0 == null || x1 == null) continue;
      minX = Math.min(minX, x0); minY = Math.min(minY, y0);
      maxX = Math.max(maxX, x1); maxY = Math.max(maxY, y1);
      n++;
    }
    if (!n || !isFinite(minX)) return null;
    return { x: minX, y: minY, w: maxX - minX, h: maxY - minY };
  }

  function fit() {
    if (!app || !model) return;
    var M = window.__avatarMetrics ? window.__avatarMetrics() : null;
    var W = M ? M.W : (window.innerWidth || 360), H = M ? M.H : (window.innerHeight || 640);
    // 模型舞台整屏取景：基准锚点固定为整屏，容器仅作挂载，不再按窄 DOM 框算 cover
    var bx = 0, by = 0, bw = W, bh = H;
    app.renderer.resize(W, H);
    var mw = model.internalModel.originalWidth, mh = model.internalModel.originalHeight;
    if (!mw || mw <= 0) mw = 4733;
    if (!mh || mh <= 0) mh = 5078;

    if (model.__box == null) model.__box = measureContentBox();
    var cb = model.__box;

    // 参考矩形：优先内容包围盒（去掉画布四周留白），测量失败回落整块画布
    var rx = 0, ry = 0, rw = mw, rh = mh;
    if (cb && cb.w > 1 && cb.h > 1) { rx = cb.x; ry = cb.y; rw = cb.w; rh = cb.h; }

    var scaleMul = (typeof window.__avatarScale === 'number' && window.__avatarScale > 0) ? window.__avatarScale : 1;
    // 预留系数 1.8：先按 contain 保证模型完整入镜不裁切，再缩到 1/1.8，四周尤其上下留足余量，不顶边；位置滑杆可再找回。
    var RESERVE = 1.8;
    var s = Math.min(bw / rw, bh / rh) / RESERVE * scaleMul;

    var cx = rx + rw / 2, cy = ry + rh / 2;
    var ox = (typeof window.__avatarOffX === 'number' ? window.__avatarOffX : 0) * W;
    var oy = (typeof window.__avatarOffY === 'number' ? window.__avatarOffY : 0) * H;
    model.scale.set(s);
    model.x = bx + bw / 2 - cx * s + ox;
    if (window.__avatarBottom) {
      model.y = by + bh - (ry + rh) * s - Math.round(bh * 0.02) + oy;
    } else {
      model.y = by + bh / 2 - cy * s + oy;
    }
    window.__fitInfo = { w: W, h: H, s: s, mw: mw, mh: mh, box: cb };

    // 模型本体屏幕包围盒（取景平移后），四周外扩约 0.5% 余量，供触摸命中；背景空白处不响应取景拖动/缩放
    var halfW = rw * s / 2 + rw * s * 0.005;
    var halfH = rh * s / 2 + rh * s * 0.005;
    var centerX = W / 2 + ox;
    var centerY = window.__avatarBottom
      ? (by + bh - (ry + rh) * s - Math.round(bh * 0.02)) + rh * s / 2 + oy
      : bh / 2 - cy * s + rh * s / 2 + oy;
    window.__modelBox = { x: centerX - halfW, y: centerY - halfH, w: halfW * 2, h: halfH * 2 };
  }

    function teardown() {
    stopCamera();
    if (model) {
      try { app.stage.removeChild(model); } catch (e) {}
      try { if (model.destroy) model.destroy(true); } catch (e) {}
      model = null;
    }
    cap = { intent: {}, expr: {}, motions: [] };
    lookTX = lookTY = lookX = lookY = bodyTarget = bodyX = 0;
    touchActive = false;
    built = false;
    currentDir = null;
  }

  // 加载后探测模型实际参数 / 表情 / 动作，构建能力表
  // 读取真机 GPU 支持的最大纹理边长；读不到时退回 4096 兜底
  function gpuMaxTextureSize() {
    try {
      var gl = app && app.renderer && (app.renderer.gl || (app.renderer.context && app.renderer.context.gl));
      if (gl) { var v = gl.getParameter(gl.MAX_TEXTURE_SIZE); if (v) return v; }
    } catch (e) {}
    return 4096;
  }

  // 方案 B：按真机纹理上限按需降级。≤上限的贴图保留原图高清；超限才在离屏 canvas
  // 等比缩到上限，替换 source 并清掉旧 GL 纹理缓存强制重传，避免老机 8192 上传空白。
  function adaptTexturesToGpu() {
    if (!model || !model.textures) return;
    var maxTex = gpuMaxTextureSize();
    model.textures.forEach(function (tex) {
      try {
        var bt = tex.baseTexture; if (!bt) return;
        var res = bt.resource; if (!res) return;
        var src = res.source; if (!src) return;
        var w = src.naturalWidth || src.width, h = src.naturalHeight || src.height;
        if (!w || !h) return;
        if (Math.max(w, h) <= maxTex) return;
        var scale = maxTex / Math.max(w, h);
        var nw = Math.max(1, Math.round(w * scale)), nh = Math.max(1, Math.round(h * scale));
        var cv = document.createElement('canvas'); cv.width = nw; cv.height = nh;
        var c2 = cv.getContext('2d'); c2.drawImage(src, 0, 0, nw, nh);
        res.source = cv;
        if ('source' in bt) bt.source = cv;
        if (bt._glTextures) {
          var glx = app.renderer.gl;
          for (var k in bt._glTextures) {
            var gt = bt._glTextures[k];
            if (gt && gt.texture && glx) { try { glx.deleteTexture(gt.texture); } catch (e) {} }
            delete bt._glTextures[k];
          }
        }
        bt.update();
      } catch (e) { recordFail('tex', String(e && e.message)); }
    });
  }

  function detectCapability() {
    cap = { intent: {}, expr: {}, motions: [] };
    if (!model) return;
    var core = model.internalModel.coreModel;
    var ids = [];
    try { ids = core.getParameterIds ? (core.getParameterIds() || []) : []; } catch (e) { ids = []; }
    Object.keys(INTENTS).forEach(function (k) {
      var def = INTENTS[k];
      var hit = null;
      for (var i = 0; i < def.ids.length; i++) {
        if (ids.indexOf(def.ids[i]) >= 0) { hit = def.ids[i]; break; }
      }
      // 个别内核不暴露参数表：退化为写入探测，交给 setIntent 容错
      if (!hit && ids.length === 0) hit = def.ids[0];
      if (hit) cap.intent[k] = { id: hit, min: def.min, max: def.max };
    });
    var mm = model.internalModel.motionManager;
    if (mm) {
      var em = mm.expressionManager;
      if (em && em.definitions) {
        em.definitions.forEach(function (d) {
          var nm = d.Name || d.name || '';
          if (nm) cap.expr[nm.toLowerCase()] = nm;
        });
      }
      if (mm.groups) Object.keys(mm.groups).forEach(function (g) { cap.motions.push(g); });
    }
  }

  // 通用参数写入：norm 对角度/视线为 -1..1，嘴型/呼吸为 0..1；缺失即静默降级
  function setIntent(intent, norm) {
    if (!model) return false;
    var p = cap.intent[intent];
    if (!p) return false;
    var v;
    if (p.min === 0 && p.max === 1) {
      v = Math.max(0, Math.min(1, norm));
    } else {
      v = p.min + (norm * 0.5 + 0.5) * (p.max - p.min);
    }
    try { model.internalModel.coreModel.setParameterValueById(p.id, v); return true; }
    catch (e) { return false; }
  }

  // 视线降级链：头部角度 → 眼球；都缺则静默
  function applyLook() {
    if (!model) return;
    lookX += (lookTX - lookX) * 0.12;
    lookY += (lookTY - lookY) * 0.12;
    if (!setIntent('angleX', lookX)) setIntent('eyeX', lookX);
    if (!setIntent('angleY', lookY)) setIntent('eyeY', lookY);
    bodyX += (bodyTarget - bodyX) * 0.1;
    setIntent('bodyX', bodyX);
  }

  function build() {
    return ensureLibs().then(function () {
      var cv = getCanvas();
      if (!cv) throw new Error('no canvas');
      if (!app) {
        app = new PIXI.Application({
          view: cv, autoStart: true, backgroundAlpha: 0,
          antialias: true, resolution: window.devicePixelRatio || 1,
          autoDensity: true
        });
      }
      var mf = modelFileFor(currentDir);
      return PIXI.live2d.Live2DModel.from(BASE + encodeURIComponent(currentDir) + '/' + encodeURIComponent(mf), { autoInteract: false });
    }).then(function (m) {
      model = m;
      app.stage.addChild(model);
      detectCapability();
      adaptTexturesToGpu();

      // 内置眨眼组（ParamEyeROpen/ParamEyeLOpen）由模型自带，不必接管
      // 待机动作循环
      var mm = model.internalModel.motionManager;
      if (mm) {
        if (!mm.groups.idle) mm.groups.idle = 'idle';
        mm.startRandomMotion('idle', 3);
      }

      // 每帧：视线/身体跟随 + 平滑嘴型写参（降级到标准嘴型 ID）。
      // 挂在 afterMotionUpdate：库紧接着会自己 saveParameters，嘴型/视线由此进副本；
      // 不在 beforeModelUpdate 二次全量保存，避免把表情叠加的部件档位固化进副本，导致背景/水部件无法随动作默认值复位。
      model.internalModel.on('afterMotionUpdate', function () {
        applyLook();
        mouthN += (mouthT - mouthN) * 0.35;
        if (!setIntent('mouthOpen', mouthN)) {
          try { model.internalModel.coreModel.setParameterValueById('ParamMouthOpenY', mouthN); } catch (e) {}
        }
      });

      fit();
      window.addEventListener('resize', fit);
      built = true;
      recordFail('draw', 'first frame ok');
      return true;
    });
  }

  // 嘴型节奏：优先实时音量包络，无包络输入时回落正弦节奏模拟
  var t = 0;
  setInterval(function () {
    if (!speaking) { mouthT = Math.max(0, mouthT - 0.08); envLevel = null; return; }
    var useEnv = envLevel != null && (Date.now() - envAt < 160) && envLevel > 0.03;
    if (useEnv) {
      mouthT += (envLevel - mouthT) * 0.5;
    } else {
      t += 0.18;
      var v = 0.45 + 0.33 * Math.sin(t) + 0.12 * Math.sin(t * 3.1);
      mouthT = Math.max(0.05, Math.min(1, v));
    }
  }, 60);

  // ---- 摄像头跟随（实验性，默认关闭；仅本机取流，不上传） ----
  function stopCamera() {
    camOn = false;
    if (camTimer) { clearInterval(camTimer); camTimer = null; }
    if (camStream) { try { camStream.getTracks().forEach(function (tr) { tr.stop(); }); } catch (e) {} camStream = null; }
    if (camVideo) { try { camVideo.srcObject = null; } catch (e) {} camVideo = null; }
    camCanvas = null; camCtx = null;
    if (!touchActive) { lookTX = 0; lookTY = 0; }
  }

  function camSample() {
    if (!camOn || !camVideo || !camCtx || camVideo.readyState < 2) return;
    try {
      camCtx.drawImage(camVideo, 0, 0, 160, 120);
      var d = camCtx.getImageData(0, 0, 160, 120).data;
      var sx = 0, sy = 0, w = 0;
      for (var y = 0; y < 120; y += 4) {
        for (var x = 0; x < 160; x += 4) {
          var i = (y * 160 + x) * 4;
          var b = (d[i] + d[i + 1] + d[i + 2]) / 3;
          if (b > 70) { sx += x * b; sy += y * b; w += b; }
        }
      }
      if (w > 0) {
        var cx = sx / w / 160 * 2 - 1, cy = sy / w / 120 * 2 - 1;
        cameraPose({ x: cx * 0.5, y: -cy * 0.5 });
      }
    } catch (e) {}
  }

  function startCamera() {
    if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) return Promise.resolve(false);
    return navigator.mediaDevices.getUserMedia({
      video: { width: { ideal: 320 }, height: { ideal: 240 }, frameRate: { ideal: 15 } }, audio: false
    }).then(function (st) {
      if (!camOn) {
        try { st.getTracks().forEach(function (tr) { tr.stop(); }); } catch (e) {}
        return false;
      }
      camStream = st; camOn = true;
      camVideo = document.createElement('video');
      camVideo.muted = true; camVideo.playsInline = true;
      camVideo.srcObject = st;
      camCanvas = document.createElement('canvas');
      camCanvas.width = 160; camCanvas.height = 120;
      camCtx = camCanvas.getContext('2d', { willReadFrequently: true });
      camVideo.play().catch(function () {});
      camTimer = setInterval(camSample, 200);
      return true;
    }).catch(function () { stopCamera(); return false; });
  }

  var api = {
    active: active,
    show: function (dir) {
      var cv = getCanvas();
      if (cv) cv.style.display = 'block';
      // 同一模型已建好：直接重新取景
      if (built && currentDir === dir) { fit(); return Promise.resolve(true); }
      // 仍在加载上一个模型：记下目标，待当前加载完成后再切，避免切换被丢弃
      if (loading) { pendingDir = dir; return Promise.resolve(false); }
      // 切换到另一个模型：拆掉旧模型再重建
      if (built) teardown();
      currentDir = dir;
      failed = false;
      loading = true;
      return build().then(function (ok) {
        loading = false;
        if (pendingDir) { var p = pendingDir; pendingDir = null; return self.show(p); }
        return ok;
      }).catch(function (e) {
        loading = false; failed = true;
        recordFail('load', e && e.message);
        if (window.__onL2DFail) window.__onL2DFail();
        if (pendingDir) { var p = pendingDir; pendingDir = null; return self.show(p); }
        return false;
      });
    },
    hide: function () {
      var cv = getCanvas();
      if (cv) cv.style.display = 'none';
      speaking = false; mouthT = 0; mouthN = 0; envLevel = null;
      stopCamera();
      if (model) { try { model.expression(); } catch (e) {} }
    },
    speak: function (on) { speaking = !!on; if (!on) mouthT = 0; },
    setMood: function (m) {
      if (!model) return;
      var keys = MOOD_EXPR[m] || [];
      var names = Object.keys(cap.expr);
      var hit = null;
      for (var i = 0; i < keys.length && !hit; i++) {
        for (var j = 0; j < names.length; j++) {
          if (names[j].indexOf(keys[i]) >= 0) { hit = cap.expr[names[j]]; break; }
        }
      }
      try { hit ? model.expression(hit) : model.expression(); } catch (e) {}
    },
    gesture: function (n) {
      if (!model) return;
      try { model.motion(n || 'wave'); } catch (e) {}
    },
    motions: function () { return (cap.motions || []).slice(); },
    expressions: function () { return Object.keys(cap.expr || {}); },
    // 触屏：点按（nx/ny 归一化 -1..1，上负下正）
    tap: function (nx, ny) {
      if (!model) return;
      touchActive = false;
      // 上半身为头部：害羞脸红 + 挥手；下半身为挥手
      if (typeof ny === 'number' && ny < -0.15) this.setMood('embarrassed');
      this.gesture('wave');
    },
    // 触屏：拖动跟随；down=false 表示抬手，回弹到居中
    drag: function (nx, ny, down) {
      if (!model) return;
      if (down) {
        touchActive = true;
        lookTX = Math.max(-1, Math.min(1, nx));
        lookTY = Math.max(-1, Math.min(1, ny));
        bodyTarget = lookTX;
      } else {
        touchActive = false;
        lookTX = 0; lookTY = 0; bodyTarget = 0;
      }
    },
    // TTS 实时音量包络（0..1）；传 null 清空包络、回落节奏模拟
    setMouthVolume: function (v) {
      if (v == null) { envLevel = null; return; }
      envLevel = Math.max(0, Math.min(1, v));
      envAt = Date.now();
    },
    // 外部姿态提供者（摄像头/未来关键点模型）写入跟随量
    cameraPose: function (pose) {
      if (!pose || touchActive) return;
      if (typeof pose.x === 'number') lookTX = Math.max(-1, Math.min(1, pose.x));
      if (typeof pose.y === 'number') lookTY = Math.max(-1, Math.min(1, pose.y));
    },
    // 摄像头跟随开关：on=true 取流，off=false 停流并回弹
    setCameraFollow: function (on) {
      if (on) {
        if (camOn) return Promise.resolve(true);
        return startCamera();
      }
      stopCamera();
      return Promise.resolve(false);
    },
    ready: function () { return built; },
    refit: function () { fit(); }
  };
  self = api;
  return api;
})();
