/* ==========================================================================
   Cubism 5 Live2D 桥接层（原生 WebGL，不依赖 pixi）
   --------------------------------------------------------------------------
   与 bridge.js（Cubism 4 / pixi 链路）对外 API 对齐；按模型 moc3 版本分流：
   v5 模型走本桥接，v4 仍走 bridge.js。模型文件经 https://l2d.local/ 拦截到外部目录。

   能力对齐：标准参数意图降级、情绪表情、待机/点按动作、音量包络嘴型（回落节奏）、
   触屏/摄像头视线跟随。Core 与 Framework5 为官方 Cubism SDK for Web 5-r.5。
   ========================================================================== */
window.L2D5 = (function () {
  var FW = null;                 // Live2DFW5 命名空间
  var BASE = window.__l2dBase || 'https://l2d.local/';
  var SHADER_PATH = 'l2d/fw5/shaders/';

  var canvas = null, gl = null;
  var model = null;               // L2D5Model 实例（extends CubismUserModel）
  var built = false, loading = false, failed = false;
  var currentDir = null;
  var pendingDir = null;
  var self = null;
  var rafId = 0, lastT = 0;

  var speaking = false, mouthT = 0, mouthN = 0;
  var envLevel = null, envAt = 0;
  var t = 0;

  // 取景缓存：fit 计算、帧渲染时叠加到 projection 矩阵（官方归一化链路）
  var fitW = 360, fitH = 640, fitScale = 1, fitOffX = 0, fitOffY = 0, drawLogged = false;

  var lookTX = 0, lookTY = 0, lookX = 0, lookY = 0;
  var bodyTarget = 0, bodyX = 0, touchActive = false;

  var camOn = false, camStream = null, camVideo = null, camCanvas = null,
      camCtx = null, camTimer = null;

  // 能力表：intent 命中参数；expr 表情名（小写->原名称）；motions 分组
  var cap = { intent: {}, expr: {}, motions: [] };

  // 诊断：记录当前失败阶段与原因，供 Java 侧 toast / 日志读取（不对外泄露模型内容）
  function recordFail(stage, msg) {
    try {
      var d = collectDiag();
      window.__lastModelFail = { bridge: 'l2d5', stage: stage, message: String(msg || ''), at: Date.now(), diag: d };
    } catch (e) {}
    console.log('L2D5_FAIL[' + stage + '] ' + msg);
  }

  // 采集 Core / Framework / moc / model / drawables / GL 就绪状态，供真机角标定位空值位置
  function collectDiag() {
    var d = {
      ua: (navigator.userAgent || '').slice(0, 120),
      gl: false, glType: window.__glType || 'none',
      core: false, fw: !!FW,
      moc: false, model: false, drawables: false,
      mocFile: '', mocSize: -1
    };
    d.gl = !!gl;
    try {
      var C = window.Live2DCubismCore;
      d.core = !!C;
 d.coreReady = !!(C && typeof C.Model === 'function' && C.Moc && C.Memory);
      d.coreVer = (C && C.Version != null) ? C.Version : -1;
    } catch (e) {}
    try {
      if (model) {
        var m = null, dc = -1;
        try { m = model.getModel ? model.getModel() : null; } catch (e) {}
        if (m && typeof m.getDrawableCount === 'function') { try { dc = m.getDrawableCount(); } catch (e) { dc = -2; } }
        d.moc = !!(model._moc);
        d.model = !!m;
        d.drawables = dc > 0;
        d.drawableCount = dc;
        d.texOk = (model._texInfo || []).length;
        d.mocFile = model._mocFile || '';
        d.mocSize = typeof model._mocSize === 'number' ? model._mocSize : -1;
      }
    } catch (e) {}
    return d;
  }

  var INTENTS = {
    mouthOpen: { ids: ['ParamMouthOpenY'], min: 0, max: 1 },
    eyeX:      { ids: ['ParamEyeBallX'],  min: -1, max: 1 },
    eyeY:      { ids: ['ParamEyeBallY'],  min: -1, max: 1 },
    angleX:    { ids: ['ParamAngleX'],     min: -30, max: 30 },
    angleY:    { ids: ['ParamAngleY'],     min: -30, max: 30 },
    bodyX:     { ids: ['ParamBodyAngleX'], min: -30, max: 30 },
    breath:    { ids: ['ParamBreath'],     min: 0, max: 1 }
  };

  var MOOD_EXPR = {
    happy:      ['heart', 'smile', 'happy', 'laugh', '爱心', '星星眼'],
    laughing:   ['heart', 'smile', 'laugh', '爱心', '星星眼'],
    love:       ['heart', 'love', '爱心', '爱心眼', '星星眼'],
    confident:  ['red', 'smile', '星星眼', '爱心'],
    sad:        ['tear', 'sad', 'cry', '哭哭', '泪'],
    wronged:    ['哭哭', '害羞', '脸红'],
    embarrassed:['red', 'shy', 'blush', '害羞', '脸红'],
    surprised:  ['sweat', 'surprise', '星星眼'],
    angry:      ['dark', 'angry', 'rage', '生气'],
    thinking:   ['sweat', 'think', '眯眼'],
    nervous:    ['sweat', 'shy', 'nervous', '紧张', '汗'],
    calm:       []
  };

  function loadScript(src) {
    return new Promise(function (res, rej) {
      var s = document.createElement('script');
      s.src = src; s.onload = res; s.onerror = rej;
      document.head.appendChild(s);
    });
  }

  // core5 为 emscripten 打包：脚本 onload 仅表示 JS 已载入，WASM 实例化异步完成。
  // 其模块对象是 thenable（暴露 onRuntimeInitialized 门控），必须等 runtime 就绪再创建 Core Model，
  // 否则真机慢内核上 Model.create 时 core runtime 未就绪 → core Model 为空 → renderer 读 drawables 报错。
  function waitCoreReady() {
    return new Promise(function (res) {
      var C = window.Live2DCubismCore;
      var done = false;
      var finish = function () { if (!done) { done = true; res(); } };
      if (!C) { finish(); return; }
      function ready() {
        try { return C && typeof C.Model === 'function' && typeof C.Moc === 'function' && !!C.Memory; } catch (e) { return false; }
      }
      if (ready()) { finish(); return; }
      if (typeof C.then === 'function') { try { C.then(finish); } catch (e) {} }
      var guard = 0;
      var iv = setInterval(function () {
        if (ready()) { clearInterval(iv); finish(); return; }
        if (++guard > 30) { clearInterval(iv); finish(); } // 3s 兜底：交由后续空值诊断报错
      }, 100);
    });
  }

  function ensureLibs() {
    if (FW && window.Live2DCubismCore) return Promise.resolve();
    return loadScript('l2d/fw5/core5.min.js')
      .then(waitCoreReady)
      .then(function () { return loadScript('l2d/fw5/fw5.js'); })
      .then(function () {
        FW = window.Live2DFW5;
        if (!FW) throw new Error('fw5 load failed');
        FW.CubismFramework.startUp(null);
        FW.CubismFramework.initialize(16 * 1024 * 1024);
      });
  }

  function getCanvas() {
    if (canvas) return canvas;
    canvas = document.getElementById('l2d5Cv');
    if (!canvas) {
      canvas = document.createElement('canvas');
      canvas.id = 'l2d5Cv';
      var box = document.getElementById('avatar');
      if (box) box.appendChild(canvas);
    }
    return canvas;
  }

  function modelFileFor(dir) {
    var reg = (window.__l2dModels && window.__l2dModels[dir]);
    if (reg && reg.model) return reg.model;
    if (typeof THEMES !== 'undefined') {
      for (var i = 0; i < THEMES.length; i++) {
        if (THEMES[i].l2d === dir && THEMES[i].model) return THEMES[i].model;
      }
    }
    return dir + '.model3.json';
  }

  /* ---------- 模型子类：加载/装配/更新/绘制 ----------
     CubismUserModel 在 FW bundle 里是 ES6 class，子类必须用 extends + super()，
     不能用老式原型链 .call(this)（会抛 "Class constructor cannot be invoked without 'new'"）。
     FW 在 ensureLibs() 后才就绪，故 class 延迟创建；方法先挂到 _L2D5Base 原型再拷贝。 */
  var L2D5Model = null;
  function _L2D5Base() {}
  function bindPrototype() {
    if (L2D5Model) return;
    L2D5Model = class extends FW.CubismUserModel {
      constructor() {
        super();
        this._modelSetting = null;
        this._modelHomeDir = null;
        this._expressions = new Map();
        this._motions = new Map();
        this._expressionCount = 0;
        this._textureCount = 0;
        this._motionCount = 0;
        this._allMotionCount = 0;
        this._idParamAngleX = FW.CubismFramework.getIdManager().getId(FW.CubismDefaultParameterId.ParamAngleX);
        this._idParamAngleY = FW.CubismFramework.getIdManager().getId(FW.CubismDefaultParameterId.ParamAngleY);
        this._idParamBodyAngleX = FW.CubismFramework.getIdManager().getId(FW.CubismDefaultParameterId.ParamBodyAngleX);
        this._updateScheduler = new FW.CubismUpdateScheduler();
        this._eyeBlinkIds = [];
        this._lipSyncIds = [];
        this._motionUpdated = false;
        this._state = 'LoadAssets';
        this._texInfo = [];
      }
    };
    Object.assign(L2D5Model.prototype, _L2D5Base.prototype);
    L2D5Model.prototype.constructor = L2D5Model;
    L2D5Model.__bound = true;
  }

  function encPath(p) { return String(p).split('/').map(encodeURIComponent).join('/'); }

  // XMLHttpRequest 取 arrayBuffer：部分真机 WebView 对 shouldInterceptRequest 自定义响应的
  // fetch().arrayBuffer() 不可靠（大二进制返回异常/空），而 XHR 链路在 v4(pixi) 真机已验证可用。
  function xhrArray(url) {
    return new Promise(function (res, rej) {
      var x = new XMLHttpRequest();
      x.open('GET', url, true);
      x.responseType = 'arraybuffer';
      x.onload = function () {
        if (x.status >= 200 && x.status < 300) { res(x.response || new ArrayBuffer(0)); }
        else rej(new Error('XHR HTTP ' + x.status));
      };
      x.onerror = function () { rej(new Error('XHR network error')); };
      x.send();
    });
  }

  _L2D5Base.prototype.fetchArray = function (url) {
    // XHR 优先，失败再回退 fetch；两条链路都拿不到 arrayBuffer 时才交给上层诊断。
    return xhrArray(url).catch(function () {
      return fetch(url).then(function (r) {
        if (!r.ok) return new ArrayBuffer(0);
        return r.arrayBuffer();
      });
    });
  };

  _L2D5Base.prototype.loadAssets = function (dir, fileName) {
    var self = this;
    this._modelHomeDir = BASE + encodeURIComponent(dir) + '/';
    return this.fetchArray(this._modelHomeDir + encPath(fileName))
      .then(function (ab) {
        if (!ab || ab.byteLength === 0) { recordFail('json', 'model3.json 加载为空或缺失'); throw new Error('model3.json empty'); }
        self._modelSetting = new FW.CubismModelSettingJson(ab, ab.byteLength);
        self.setupModel();
      });
  };

  _L2D5Base.prototype.setupModel = function () {
    var self = this, setting = this._modelSetting;

    // 1) Moc
    var mocFile = setting.getModelFileName();
    var mocUrl = this._modelHomeDir + encPath(mocFile);
    this.fetchArray(mocUrl).then(function (ab) {
      self._mocFile = mocFile;
      self._mocUrl = mocUrl;
      self._mocSize = (ab && typeof ab.byteLength === 'number') ? ab.byteLength : -1;
      if (!ab || self._mocSize <= 0) {
        recordFail('moc', 'moc3 读取为空 size=' + self._mocSize + ' file=' + mocFile);
        throw new Error('moc3 empty (' + self._mocSize + ')');
      }
      self.loadModel(ab, false);
      var m = self.getModel();
      var dc = -1;
      if (m && typeof m.getDrawableCount === 'function') { try { dc = m.getDrawableCount(); } catch (e) { dc = -2; } }
      if (!m) { recordFail('moc', 'Core5 未能解析 moc3 模型文件 (model 为空)'); throw new Error('moc3 parse failed'); }
      if (!(dc > 0)) { recordFail('moc', 'Core5 drawable 数量为 0 (core 实例化不完整) count=' + dc); throw new Error('drawables empty'); }
      loadExpression();
    }).catch(function (err) { recordFail('moc', err && err.message); if (window.__onL2DFail) window.__onL2DFail(); });

    function loadExpression() {
      var count = setting.getExpressionCount();
      if (count <= 0) { loadPhysics(); return; }
      var done = 0;
      for (var i = 0; i < count; i++) {
        var name = setting.getExpressionName(i);
        var file = setting.getExpressionFileName(i);
        var onFail = function () { if (++done >= count) loadPhysics(); };
        self.fetchArray(self._modelHomeDir + encPath(file)).then(function (ab) {
          var m = self.loadExpression(ab, ab.byteLength, name);
          if (m) self._expressions.set(name, m);
          if (++done >= count) loadPhysics();
        }).catch(onFail);
      }
    }

    function loadPhysics() {
      var p = setting.getPhysicsFileName();
      if (!p) { loadPose(); return; }
      self.fetchArray(self._modelHomeDir + encPath(p)).then(function (ab) {
        self.loadPhysics(ab, ab.byteLength);
        if (self._physics) {
          self._updateScheduler.addUpdatableList(new FW.CubismPhysicsUpdater(self._physics));
        }
        loadPose();
      }).catch(function () { loadPose(); });
    }

    function loadPose() {
      var p = setting.getPoseFileName();
      if (!p) { setupEyeBlink(); return; }
      self.fetchArray(self._modelHomeDir + encPath(p)).then(function (ab) {
        self.loadPose(ab, ab.byteLength);
        if (self._pose) {
          self._updateScheduler.addUpdatableList(new FW.CubismPoseUpdater(self._pose));
        }
        setupEyeBlink();
      }).catch(function () { setupEyeBlink(); });
    }

    function setupEyeBlink() {
      var c = setting.getEyeBlinkParameterCount();
      self._eyeBlinkIds = [];
      for (var i = 0; i < c; i++) self._eyeBlinkIds.push(setting.getEyeBlinkParameterId(i));
      if (c > 0) {
        self._eyeBlink = FW.CubismEyeBlink.create(setting);
        self._updateScheduler.addUpdatableList(new FW.CubismEyeBlinkUpdater(function () { return self._motionUpdated; }, self._eyeBlink));
      }
      setupBreath();
    }

    function setupBreath() {
      self._breath = FW.CubismBreath.create();
      var bp = [
        new FW.BreathParameterData(self._idParamAngleX, 0, 15, 6.5345, 0.5),
        new FW.BreathParameterData(self._idParamAngleY, 0, 8, 3.5345, 0.5),
        new FW.BreathParameterData(self._idParamBodyAngleX, 0, 4, 15.5345, 0.5)
      ];
      self._breath.setParameters(bp);
      self._updateScheduler.addUpdatableList(new FW.CubismBreathUpdater(self._breath));
      setupLipSync();
    }

    function setupLipSync() {
      var c = setting.getLipSyncParameterCount();
      self._lipSyncIds = [];
      for (var i = 0; i < c; i++) self._lipSyncIds.push(setting.getLipSyncParameterId(i));
      setupLook();
    }

    function setupLook() {
      self._look = FW.CubismLook.create();
      var lp = [
        new FW.LookParameterData(self._idParamAngleX, 30, 0, 0),
        new FW.LookParameterData(self._idParamAngleY, 0, 30, 0),
        new FW.LookParameterData(self._idParamBodyAngleX, 10, 0, 0)
      ];
      self._look.setParameters(lp);
      self._updateScheduler.addUpdatableList(new FW.CubismLookUpdater(self._look, self._dragManager));
      finalize();
    }

    function finalize() {
      self._updateScheduler.sortUpdatableList();
      var layout = new Map();
      setting.getLayoutMap(layout);
      self.getModelMatrix().setupFromLayout(layout);
      loadMotion();
    }

    function loadMotion() {
      var groups = [], gCount = setting.getMotionGroupCount();
      self._allMotionCount = 0;
      for (var i = 0; i < gCount; i++) {
        var g = setting.getMotionGroupName(i);
        groups.push(g);
        self._allMotionCount += setting.getMotionCount(g);
      }
      if (self._allMotionCount === 0) {
        finishRenderer();
        return;
      }
      var loaded = 0;
      groups.forEach(function (g) {
        var n = setting.getMotionCount(g);
        for (var i = 0; i < n; i++) {
          var file = setting.getMotionFileName(g, i);
          var name = g + '_' + i;
          var onMotionFail = function () { if (++loaded >= self._allMotionCount) finishRenderer(); };
          self.fetchArray(self._modelHomeDir + encPath(file)).then(function (ab) {
            var m = self.loadMotion(ab, ab.byteLength, name, null, null, setting, g, i, false);
            if (m) {
              m.setEffectIds(self._eyeBlinkIds, self._lipSyncIds);
              self._motions.set(name, m);
            }
            if (++loaded >= self._allMotionCount) finishRenderer();
          }).catch(onMotionFail);
        }
      });
    }

    function finishRenderer() {
      var cv = getCanvas();
      var m = null, rdc = -1;
      try { m = self.getModel(); } catch (e) {}
      if (m && typeof m.getDrawableCount === 'function') { try { rdc = m.getDrawableCount(); } catch (e) { rdc = -2; } }
      if (!m || !(rdc > 0)) { recordFail('renderer', 'renderer 创建前 model/drawable 为空 count=' + rdc); throw new Error('drawables empty'); }
      try {
        self.createRenderer(cv.width, cv.height);
        if (!self.getRenderer()) { recordFail('renderer', 'renderer 创建为空'); throw new Error('renderer null'); }
        self.setupTextures();
        self.getRenderer().startUp(gl);
        self.getRenderer().loadShaders(SHADER_PATH);
        recordFail('renderer', 'renderer ready');
      } catch (e) {
        recordFail('renderer', e && e.message); if (window.__onL2DFail) window.__onL2DFail(); return;
      }
      self._state = 'CompleteSetup';
      fit();
    }
  };

  _L2D5Base.prototype.setupTextures = function () {
    var self = this, setting = this._modelSetting;
    var count = setting.getTextureCount();
    var done = 0;
    for (var i = 0; i < count; i++) {
      var file = setting.getTextureFileName(i);
      if (!file) { if (++done >= count) onAllTex(); continue; }
      var url = this._modelHomeDir + encPath(file);
      var img = new Image();
      img.onload = (function (index) {
        return function () {
          try {
            var tex = gl.createTexture();
            gl.bindTexture(gl.TEXTURE_2D, tex);
            gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR);
            gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
            gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, 1);
            gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, img);
            gl.generateMipmap(gl.TEXTURE_2D);
            gl.bindTexture(gl.TEXTURE_2D, null);
            self.getRenderer().bindTexture(index, tex);
            self._texInfo.push(tex);
          } catch (e) {}
          if (++done >= count) onAllTex();
        };
      })(i);
      img.onerror = function () { if (++done >= count) onAllTex(); };
      img.src = url;
    }
    function onAllTex() { try { self.getRenderer().setIsPremultipliedAlpha(true); } catch (e) {} recordFail('texture', 'texture ready: ' + self._texInfo.length + '/' + count); }
  };

  _L2D5Base.prototype.update = function (dtSec) {
    if (this._state !== 'CompleteSetup') return;
    var model = this.getModel();
    model.loadParameters();
    this._motionUpdated = false;
    if (this._motionManager.isFinished()) {
      this.startRandomMotion('Idle', 1);
    } else {
      this._motionUpdated = this._motionManager.updateMotion(model, dtSec);
    }
    model.saveParameters();
    this._updateScheduler.onLateUpdate(model, dtSec);
    model.update();
  };

  _L2D5Base.prototype.startMotion = function (group, no, priority) {
    var setting = this._modelSetting;
    var name = group + '_' + no;
    var motion = this._motions.get(name);
    if (!motion) return -1;
    if (priority === 3) this._motionManager.setReservePriority(priority);
    else if (!this._motionManager.reserveMotion(priority)) return -1;
    return this._motionManager.startMotionPriority(motion, false, priority);
  };

  _L2D5Base.prototype.startRandomMotion = function (group, priority) {
    var setting = this._modelSetting;
    if (setting.getMotionCount(group) === 0) return -1;
    var no = Math.floor(Math.random() * setting.getMotionCount(group));
    return this.startMotion(group, no, priority);
  };

  _L2D5Base.prototype.setExpression = function (name) {
    var m = this._expressions.get(name);
    if (m) this._expressionManager.startMotion(m, false);
  };

  _L2D5Base.prototype.doDraw = function () {
    var renderer = this.getRenderer();
    if (!renderer) return;
    var cv = getCanvas();
    renderer.setRenderState(null, [0, 0, cv.width, cv.height]);
    renderer.drawModel(SHADER_PATH);
  };

  /* ---------- 能力探测 / 参数写入 ---------- */
  function detectCapability() {
    cap = { intent: {}, expr: {}, motions: [] };
    if (!model) return;
    var m = model.getModel();
    if (!m) return;
    var ids = [];
    try {
      var cnt = m.getParameterCount();
      for (var i = 0; i < cnt; i++) { var id = m.getParameterId(i); if (id) ids.push(id); }
    } catch (e) { ids = []; }
    Object.keys(INTENTS).forEach(function (k) {
      var def = INTENTS[k], hit = null;
      for (var i = 0; i < def.ids.length; i++) {
        if (ids.indexOf(def.ids[i]) >= 0) { hit = def.ids[i]; break; }
      }
      if (!hit && ids.length === 0) hit = def.ids[0];
      if (hit) cap.intent[k] = { id: hit, min: def.min, max: def.max };
    });
    if (model._expressions) {
      model._expressions.forEach(function (_m, name) { cap.expr[name.toLowerCase()] = name; });
    }
    if (model._modelSetting) {
      var g = model._modelSetting.getMotionGroupCount();
      for (var i = 0; i < g; i++) cap.motions.push(model._modelSetting.getMotionGroupName(i));
    }
  }

  function setIntent(intent, norm) {
    if (!model) return false;
    var p = cap.intent[intent];
    if (!p) return false;
    var v;
    if (p.min === 0 && p.max === 1) v = Math.max(0, Math.min(1, norm));
    else v = p.min + (norm * 0.5 + 0.5) * (p.max - p.min);
    try { model.getModel().setParameterValueById(p.id, v); return true; }
    catch (e) { return false; }
  }

  function applyLook() {
    if (!model) return;
    lookX += (lookTX - lookX) * 0.12;
    lookY += (lookTY - lookY) * 0.12;
    if (!setIntent('angleX', lookX)) setIntent('eyeX', lookX);
    if (!setIntent('angleY', lookY)) setIntent('eyeY', lookY);
    bodyX += (bodyTarget - bodyX) * 0.1;
    setIntent('bodyX', bodyX);
  }

  /* ---------- 取景 ---------- */
  var projection = null;

  // 遍历所有 drawable 顶点，求模型内容几何包围盒（模型画布空间）；失败返回 null。基准帧只测一次缓存。
  function measureContentBox() {
    var m = model.getModel();
    if (!m) return null;
    var count = 0;
    try { count = m.getDrawableCount(); } catch (e) { return null; }
    var minX = Infinity, minY = Infinity, maxX = -Infinity, maxY = -Infinity, n = 0;
    for (var i = 0; i < count; i++) {
      var v;
      try { v = m.getDrawableVertices(i); } catch (e) { continue; }
      if (!v || v.length < 2) continue;
      for (var k = 0; k < v.length; k += 2) {
        minX = Math.min(minX, v[k]); maxX = Math.max(maxX, v[k]);
        minY = Math.min(minY, v[k + 1]); maxY = Math.max(maxY, v[k + 1]);
      }
      n++;
    }
    if (!n || !isFinite(minX)) return null;
    return { x: minX, y: minY, w: maxX - minX, h: maxY - minY };
  }

  function fit() {
    if (!model) return;
    if (!model.getModel()) return;
    var M = window.__avatarMetrics ? window.__avatarMetrics() : null;
    var W = M ? M.W : (window.innerWidth || 360), H = M ? M.H : (window.innerHeight || 640);
    var cv = getCanvas();
    cv.width = W; cv.height = H;
    if (model.getRenderer()) model.setRenderTargetSize(W, H);
    var cw = model.getModel().getCanvasWidth(), ch = model.getModel().getCanvasHeight();
    if (!cw || cw <= 0) cw = 4733;
    if (!ch || ch <= 0) ch = 5078;

    if (model.__box == null) model.__box = measureContentBox();

    var scaleMul = (typeof window.__avatarScale === 'number' && window.__avatarScale > 0) ? window.__avatarScale : 1;
    var offX = (typeof window.__avatarOffX === 'number' ? window.__avatarOffX : 0);
    var offY = (typeof window.__avatarOffY === 'number' ? window.__avatarOffY : 0);

    // 归一化（对齐官方 sample）：modelMatrix 把模型画布映射到 NDC 宽 2.0；
    // 不再往里塞屏幕像素坐标，宽高比适配与取景缩放/平移交给每帧 projection 叠加。
    var mm = model.getModelMatrix();
    mm.loadIdentity();
    if (cw > 1 && W < H) { mm.setWidth(2.0); } else { mm.setHeight(2.0); }

    fitW = W; fitH = H; fitScale = scaleMul; fitOffX = offX; fitOffY = offY;
    window.__fitInfo = { w: W, h: H, cw: cw, ch: ch, box: model.__box };

    // 模型本体屏幕包围盒（居中 + 取景平移），四周外扩约 0.5% 余量，供触摸命中；背景空白处不响应取景拖动/缩放
    var mb = model.__box;
    if (mb && mb.w > 1 && mb.h > 1) {
      var baseS = Math.min(W / cw, H / ch) / 1.8 * scaleMul;
      var mcx = W / 2 + offX * W, mcy = H / 2 - offY * H;
      var halfW = mb.w * baseS / 2 * 1.005, halfH = mb.h * baseS / 2 * 1.005;
      window.__modelBox = { x: mcx - halfW, y: mcy - halfH, w: halfW * 2, h: halfH * 2 };
    } else {
      window.__modelBox = null;
    }
  }

  function frameLoop(now) {
    rafId = requestAnimationFrame(frameLoop);
    if (!built || !model || model._state !== 'CompleteSetup') return;
    var dt = lastT ? (now - lastT) / 1000 : 1 / 60;
    lastT = now;
    if (dt > 0.1) dt = 0.1;

    applyLook();
    mouthN += (mouthT - mouthN) * 0.35;
    if (!setIntent('mouthOpen', mouthN)) {
      try { model.getModel().setParameterValueById('ParamMouthOpenY', mouthN); } catch (e) {}
    }

    try {
      model.update(dt);

      if (!projection) projection = new FW.CubismMatrix44();
      projection.loadIdentity();
      // 宽高比归一化（官方 sample：竖屏横长模型按宽适配，其余按高适配）
      var cw = model.getModel().getCanvasWidth();
      if (cw > 1 && fitW < fitH) { projection.scale(1.0, fitW / fitH); }
      else { projection.scale(fitH / fitW, 1.0); }
      // 取景缩放与平移（用户滑杆）叠加在归一化投影上
      projection.scale(fitScale, fitScale);
      projection.translate(fitOffX, -fitOffY);
      projection.multiplyByMatrix(model.getModelMatrix());
      model.getRenderer().setMvpMatrix(projection);
      model.doDraw();
      if (!drawLogged) { drawLogged = true; recordFail('draw', 'first frame ok'); }
    } catch (e) {
      if (!drawLogged) { drawLogged = true; recordFail('draw', e && e.message); if (window.__onL2DFail) window.__onL2DFail(); }
    }
  }

  function teardown() {
    stopCamera();
    if (rafId) { cancelAnimationFrame(rafId); rafId = 0; }
    if (model) {
      try { model.release(); } catch (e) {}
      model = null;
    }
    cap = { intent: {}, expr: {}, motions: [] };
    lookTX = lookTY = lookX = lookY = bodyTarget = bodyX = 0;
    touchActive = false;
    built = false; currentDir = null;
  }

  /* ---------- 摄像头跟随 ---------- */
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
      if (!camOn) { try { st.getTracks().forEach(function (tr) { tr.stop(); }); } catch (e) {} return false; }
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

  /* ---------- 嘴型节奏 ---------- */
  setInterval(function () {
    if (!speaking) { mouthT = Math.max(0, mouthT - 0.08); envLevel = null; return; }
    var useEnv = envLevel != null && (Date.now() - envAt < 160) && envLevel > 0.03;
    if (useEnv) { mouthT += (envLevel - mouthT) * 0.5; }
    else {
      t += 0.18;
      var v = 0.45 + 0.33 * Math.sin(t) + 0.12 * Math.sin(t * 3.1);
      mouthT = Math.max(0.05, Math.min(1, v));
    }
  }, 60);

  /* ---------- 对外 API（对齐 window.L2D） ---------- */
  var api = {
    active: function () { return !!(built && getCanvas() && getCanvas().style.display !== 'none'); },
    ready: function () { return built; },
    refit: function () { fit(); },

    show: function (dir) {
      var cv = getCanvas();
      if (cv) cv.style.display = 'block';
      if (built && currentDir === dir) { fit(); return Promise.resolve(true); }
      // 仍在加载上一个模型：记下目标，待当前加载完成后再切，避免切换被丢弃
      if (loading) { pendingDir = dir; return Promise.resolve(false); }
      if (built) teardown();
      currentDir = dir; failed = false; loading = true;

      return ensureLibs().then(function () {
        bindPrototype();
        cv = getCanvas();
        var opts = { alpha: true, antialias: true, premultipliedAlpha: true, preserveDrawingBuffer: false };
        var g2 = cv.getContext('webgl2', opts);
        gl = g2 || cv.getContext('webgl', opts);
        window.__glType = g2 ? 'webgl2' : (gl ? 'webgl' : 'none');
        if (!gl) throw new Error('webgl unavailable');
        var m = new L2D5Model();
        model = m;
        return m.loadAssets(dir, modelFileFor(dir));
      }).then(function () {
        detectCapability();
        fit();
        window.addEventListener('resize', fit);
        built = true; loading = false;
        rafId = requestAnimationFrame(frameLoop);
        if (pendingDir) { var p = pendingDir; pendingDir = null; return self.show(p); }
        return true;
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
      if (rafId) { cancelAnimationFrame(rafId); rafId = 0; }
      if (model) { try { model.setExpression(''); } catch (e) {} }
    },

    speak: function (on) { speaking = !!on; if (!on) mouthT = 0; },

    setMood: function (m) {
      if (!model) return;
      var keys = MOOD_EXPR[m] || [];
      var names = Object.keys(cap.expr), hit = null;
      for (var i = 0; i < keys.length && !hit; i++) {
        for (var j = 0; j < names.length; j++) {
          if (names[j].indexOf(keys[i]) >= 0) { hit = cap.expr[names[j]]; break; }
        }
      }
      try { hit ? model.setExpression(hit) : model.setExpression(''); } catch (e) {}
    },

    gesture: function (n) {
      if (!model) return;
      var g = n || 'TapBody';
      try {
        var setting = model._modelSetting;
        if (setting.getMotionCount(g) > 0) model.startRandomMotion(g, 2);
      } catch (e) {}
    },
    motions: function () { return (cap.motions || []).slice(); },
    expressions: function () { return Object.keys(cap.expr || {}); },

    tap: function (nx, ny) {
      if (!model) return;
      touchActive = false;
      if (typeof ny === 'number' && ny < -0.15) this.setMood('embarrassed');
      this.gesture('TapBody');
    },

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

    setMouthVolume: function (v) {
      if (v == null) { envLevel = null; return; }
      envLevel = Math.max(0, Math.min(1, v));
      envAt = Date.now();
    },

    cameraPose: function (pose) {
      if (!pose || touchActive) return;
      if (typeof pose.x === 'number') lookTX = Math.max(-1, Math.min(1, pose.x));
      if (typeof pose.y === 'number') lookTY = Math.max(-1, Math.min(1, pose.y));
    },

    setCameraFollow: function (on) {
      if (on) { if (camOn) return Promise.resolve(true); camOn = true; return startCamera(); }
      stopCamera();
      return Promise.resolve(false);
    }
  };
  self = api;
  return api;
})();
