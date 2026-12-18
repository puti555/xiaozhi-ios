/* ==========================================================================
   Live3D (VRM) 主题桥接层（通用，适配 VRM 0.x / 1.0）
   --------------------------------------------------------------------------
   模型本体【不随 APK 打包】，运行时由 Android 端 shouldInterceptRequest
   拦截 https://vrm.local/<rel>，读取 App 外部目录 files/vrm/<dir>/<file>。
   模型缺失 / 损坏 / WebGL 不可用时，前端自动回退上一静态主题。

   对外接口与 Live2D 桥接（window.L2D）保持同名同参，便于主题层统一分派：
     show(dir, file) / hide() / speak(on) / setMood(m) / gesture(n)
     tap(nx, ny) / drag(nx, ny, down) / setMouthVolume(v)
     cameraPose(pose) / setCameraFollow(on) / ready()

   交互覆盖：待机呼吸、自动眨眼、音量包络口型、情绪表情、视线/头部跟随、
   身体随动、触屏点按、拖拽回弹、摄像头粗跟随（默认关、本地不上传）。
   能力缺失即走降级链：骨骼/表达式缺失 → 静默跳过，不报错不崩。
   ========================================================================== */
window.VRM = (function () {
  var BASE = window.__vrmBase || 'https://vrm.local/';
  var BUNDLE = 'vrm/three-vrm.bundle.min.js';

  var renderer = null, scene = null, camera = null, loader = null, vrm = null;
  var canvas = null, built = false, loading = false;
  var currentDir = null, currentFile = null;

  var speaking = false, mouthT = 0, mouthN = 0, envLevel = null, envAt = 0;
  var mood = 'calm';

  // 视线 / 身体跟随（带阻尼）
  var lookTX = 0, lookTY = 0, lookX = 0, lookY = 0;
  var bodyTarget = 0, bodyX = 0, touchActive = false;

  var exprMap = {};            // 小写名 -> 原始表达式名
  var boneCache = {};
  var rafId = 0, lastT = 0, clock = null;
  var disposed = false;

  // 摄像头跟随
  var camOn = false, camStream = null, camVideo = null, camCanvas = null,
      camCtx = null, camTimer = null;

  // 眨眼
  var blinkTimer = null, blinkOn = false;
  // 挥手手臂回弹定时器
  var armTimer = null;

  // 画质降级：2 满档 / 1 降像素比 / 0 静态兜底；按运行帧率自动下调
  var quality = 2, frameAcc = 0, frameN = 0, slowStreak = 0;

  // 模型整体朝向校正（弧度）。部分模型导出时朝向绕 Y 轴偏 180°，加载后拧正；
  // 若后续遇到本就正面朝相机的模型显示成背面，把它改为 0 即可。
  var MODEL_YAW = Math.PI;

  function loadScript(src) {
    return new Promise(function (res, rej) {
      var s = document.createElement('script');
      s.src = src; s.onload = res; s.onerror = rej;
      document.head.appendChild(s);
    });
  }

  function ensureLibs() {
    if (window.THREE && window.XZVRM && window.XZVRM.VRMLoaderPlugin) return Promise.resolve();
    return loadScript(BUNDLE);
  }

  function getCanvas() {
    if (canvas) return canvas;
    canvas = document.getElementById('vrmCv');
    return canvas;
  }

  function bone(name) {
    if (boneCache[name] !== undefined) return boneCache[name];
    var n = (vrm && vrm.humanoid) ? vrm.humanoid.getNormalizedBoneNode(name) : null;
    boneCache[name] = n;
    return n;
  }

  function refreshExprMap() {
    exprMap = {};
    var em = vrm && vrm.expressionManager;
    if (!em) return;
    var map = em.expressionMap || {};
    Object.keys(map).forEach(function (n) { exprMap[n.toLowerCase()] = n; });
  }

  // 写表达式：先按 preset 精确名，再按原始名子串匹配；缺失静默
  function setExpr(name, w) {
    var em = vrm && vrm.expressionManager;
    if (!em) return false;
    var real = exprMap[name.toLowerCase()] || exprMap[name] || null;
    if (!real) {
      var lw = name.toLowerCase();
      var hit = null;
      Object.keys(exprMap).forEach(function (l) { if (!hit && l.indexOf(lw) >= 0) hit = exprMap[l]; });
      real = hit;
    }
    if (!real) return false;
    em.setValue(real, Math.max(0, Math.min(1, w)));
    return true;
  }

  // 情绪 -> 候选表达式关键词（小写子串匹配，兼容不同模型命名）
  var MOOD = {
    happy:       ['happy', 'joy', 'smile', '爱心', '星星眼'],
    laughing:    ['happy', 'joy', 'laugh', '爱心', '星星眼'],
    love:        ['heart', 'love', '爱心', '爱心眼', '星星眼'],
    confident:   ['happy', 'relaxed', '星星眼'],
    sad:         ['sad', 'sorrow', 'tear', '哭哭', '泪'],
    wronged:     ['sad', 'relaxed', '哭哭', '害羞'],
    embarrassed: ['relaxed', 'shy', 'blush', '害羞', '脸红'],
    surprised:   ['surprised', 'sweat', '星星眼', 'aa'],
    angry:       ['angry', 'rage', '生气'],
    thinking:    ['relaxed', 'think', '眯眼'],
    nervous:     ['sweat', 'shy', 'nervous', '紧张', '汗'],
    calm:        []
  };
  var MOOD_CLEAR = ['happy', 'joy', 'sad', 'sorrow', 'angry', 'relaxed', 'surprised', 'smile', 'tear', '哭哭', '害羞', 'love', 'nervous'];

  function applyMood() {
    if (!vrm) return;
    MOOD_CLEAR.forEach(function (k) { setExpr(k, 0); });
    var cands = MOOD[mood] || [];
    for (var i = 0; i < cands.length; i++) {
      var lw = cands[i].toLowerCase(), hit = null;
      Object.keys(exprMap).forEach(function (l) { if (!hit && l.indexOf(lw) >= 0) hit = exprMap[l]; });
      if (hit) { vrm.expressionManager.setValue(hit, 0.85); break; }
    }
  }

  // 口型候选组（VRM0 为 A/I/U/E/O，VRM1 为 aa/ih/ou/ee/oh）；命中第一个存在的
  var MOUTH_GROUPS = ['aa', 'oh', 'a', 'o', 'ou', 'ih', 'ee', 'eu'];

  function applyMouth() {
    if (!vrm) return;
    mouthN += (mouthT - mouthN) * 0.35;
    var used = null;
    for (var i = 0; i < MOUTH_GROUPS.length; i++) {
      if (setExpr(MOUTH_GROUPS[i], mouthN)) { used = MOUTH_GROUPS[i]; break; }
    }
    // 清掉未使用的口型组，避免多组叠加
    if (used) MOUTH_GROUPS.forEach(function (g) { if (g !== used) setExpr(g, 0); });
  }

  function applyFollow() {
    if (!vrm) return;
    lookX += (lookTX - lookX) * 0.12;
    lookY += (lookTY - lookY) * 0.12;
    bodyX += (bodyTarget - bodyX) * 0.10;

    var head = bone('head'), neck = bone('neck');
    var yaw = lookX * 0.5, pitch = -lookY * 0.35;
    if (head) { head.rotation.y = yaw; head.rotation.x = pitch; }
    if (neck) { neck.rotation.y = yaw * 0.35; neck.rotation.x = pitch * 0.3; }

    // 眼球视线（VRM0 为 LookLeft/Right/Up/Down 组，VRM1 同名 preset）
    var gx = lookX, gy = lookY;
    setExpr('lookLeft', Math.max(0, -gx));
    setExpr('lookRight', Math.max(0, gx));
    setExpr('lookUp', Math.max(0, -gy));
    setExpr('lookDown', Math.max(0, gy));

    var spine = bone('spine') || bone('chest') || bone('upperChest');
    if (spine) spine.rotation.z = bodyX * 0.12;
  }

  function applyBreath(t) {
    if (!vrm) return;
    var spine = bone('spine') || bone('chest');
    if (spine) {
      var br = Math.sin(t * 2 * Math.PI / 3.4) * 0.012;
      spine.scale.set(1, 1 + br, 1);
    }
    // 待机头部极轻微浮动，避免僵直
    var head = bone('head');
    if (head && !touchActive) {
      head.rotation.z = Math.sin(t * 2 * Math.PI / 5.1) * 0.015;
    }
  }

  function fit() {
    if (!renderer || !scene || !camera || !vrm) return;
    var M = window.__avatarMetrics ? window.__avatarMetrics() : null;
    var W = M ? M.W : (window.innerWidth || 360), H = M ? M.H : (window.innerHeight || 640);
    var box = new THREE.Box3().setFromObject(vrm.scene);
    var size = box.getSize(new THREE.Vector3());
    var center = box.getCenter(new THREE.Vector3());
    vrm.scene.position.sub(center);
    var modelH = size.y || 1;
    var modelW = size.x || 1;
    var fov = camera.fov * Math.PI / 180;
    var aspect = W / H;
    // 宽高比必须随画布同步，否则竖屏下垂直视锥偏紧、头顶被裁
    camera.aspect = aspect;
    camera.updateProjectionMatrix();
    var scaleMul = (typeof window.__avatarScale === 'number' && window.__avatarScale > 0) ? window.__avatarScale : 1;
    // 距离同时覆盖身高与肩宽（完整入镜）；上方留出头部/发饰余量，避免头顶被裁
    var tanV = Math.tan(fov / 2);
    var distH = (modelH / 2) / tanV;
    var distW = (modelW / 2) / (tanV * aspect);
    // 预留系数 1.8：相机距离放大 1.8 倍，模型完整入镜且四周尤其上下留足余量，不顶边不裁切
    var RESERVE = 1.8;
    var dist = Math.max(distH, distW) * RESERVE / scaleMul;
    camera.position.set(0, modelH * 0.03, dist);
    camera.lookAt(0, 0, 0);
    // 左右/上下平移：按模型身高折算；offY 前端“下为正”，Three Y 向上故取负
    var offX = typeof window.__avatarOffX === 'number' ? window.__avatarOffX : 0;
    var offY = typeof window.__avatarOffY === 'number' ? window.__avatarOffY : 0;
    vrm.scene.position.x = offX * modelH * 1.2;
    vrm.scene.position.y = -offY * modelH * 1.2;
    renderer.setSize(W, H, false);
    window.__fitInfo = { w: W, h: H, modelH: modelH, dist: dist };

    // 模型本体屏幕包围盒（居中 + 取景平移），四周外扩约 0.5% 余量，供触摸命中；背景空白处不响应取景拖动/缩放
    var baseH = H * scaleMul / 1.8;
    var baseW = baseH * (modelW / modelH);
    var mcx = W / 2 + offX * W, mcy = H / 2 - offY * H;
    var halfW = baseW / 2 * 1.005, halfH = baseH / 2 * 1.005;
    window.__modelBox = { x: mcx - halfW, y: mcy - halfH, w: halfW * 2, h: halfH * 2 };
  }

  function initRenderer() {
    var cv = getCanvas();
    if (!cv) throw new Error('no canvas');
    var antialias = quality >= 1;
    renderer = new THREE.WebGLRenderer({ canvas: cv, alpha: true, antialias: antialias, powerPreference: 'high-performance' });
    renderer.setPixelRatio(Math.min(window.devicePixelRatio || 1, quality >= 1 ? 2 : 1));
    // 显式 sRGB 输出；Reinhard 线性映射柔和压回 >1 高光，色相偏移小，贴近原模型颜色
    renderer.outputColorSpace = THREE.SRGBColorSpace;
    renderer.toneMapping = THREE.ReinhardToneMapping;
    renderer.toneMappingExposure = 1.0;
    scene = new THREE.Scene();
    camera = new THREE.PerspectiveCamera(28, 1, 0.1, 30);

    // 灯光仅做最小幅度下压：环境光略降避免填平暗部，主光保留明暗对比，尽量不动贴图原色
    var amb = new THREE.AmbientLight(0xffffff, 0.55);
    var hemi = new THREE.HemisphereLight(0xffffff, 0x444466, 0.35);
    var dir = new THREE.DirectionalLight(0xffffff, 1.0);
    dir.position.set(1, 1.5, 1);
    scene.add(amb); scene.add(hemi); scene.add(dir);

    loader = new window.XZVRM.GLTFLoader();
    loader.register(function (parser) { return new window.XZVRM.VRMLoaderPlugin(parser); });
  }

  // 遍历模型材质贴图，开启各向异性采样，改善放大/斜看时贴图发糊；老 GPU 上限为 1 时无害
  function configureTextures() {
    if (!vrm || !renderer) return;
    var maxAniso = 1;
    try { maxAniso = renderer.capabilities.getMaxAnisotropy() || 1; } catch (e) { maxAniso = 1; }
    var slots = ['map', 'normalMap', 'roughnessMap', 'metalnessMap', 'aoMap', 'emissiveMap', 'alphaMap'];
    vrm.scene.traverse(function (o) {
      var mats = o.material ? (Array.isArray(o.material) ? o.material : [o.material]) : [];
      mats.forEach(function (m) {
        if (!m) return;
        slots.forEach(function (k) {
          var t = m[k];
          if (t && t.isTexture) { try { t.anisotropy = maxAniso; t.needsUpdate = true; } catch (e) {} }
        });
      });
    });
  }

  function loadModel() {
    var url = BASE + currentDir + '/' + encodeURIComponent(currentFile);
    return new Promise(function (resolve, reject) {
      loader.load(url, function (gltf) {
        vrm = gltf.userData.vrm;
        if (!vrm) { reject(new Error('not a vrm model')); return; }
        try { window.XZVRM.VRMUtils.removeUnnecessaryJoints(gltf.scene); } catch (e) {}
        vrm.scene.rotation.y = MODEL_YAW;
        scene.add(vrm.scene);
        configureTextures();
        refreshExprMap();
        boneCache = {};
        fit();
        scheduleBlink();
        resolve(true);
      }, undefined, function (err) { reject(err || new Error('load failed')); });
    });
  }

  function loop(now) {
    rafId = requestAnimationFrame(loop);
    if (!vrm || !renderer) return;
    if (!clock) clock = new THREE.Clock();
    var dt = Math.min(clock.getDelta(), 0.05);
    var t = now / 1000;

    // 帧率监测：持续偏慢则降一档画质
    frameAcc += dt; frameN++;
    if (frameN >= 45) {
      var avg = frameAcc / frameN;
      if (avg > 0.028 && quality > 0) { slowStreak++; } else { slowStreak = 0; }
      if (slowStreak >= 2) { downgrade(); slowStreak = 0; }
      frameAcc = 0; frameN = 0;
    }

    applyFollow();
    applyBreath(t);
    applyMouth();
    if (blinkOn) setExpr('blink', 0.9); else setExpr('blink', 0);

    vrm.update(dt);
    renderer.render(scene, camera);
  }

  function downgrade() {
    quality--;
    try {
      if (renderer) {
        renderer.setPixelRatio(quality >= 1 ? Math.min(window.devicePixelRatio || 1, 2) : 1);
        renderer.setSize(window.innerWidth || 360, window.innerHeight || 640, false);
      }
    } catch (e) {}
  }

  function scheduleBlink() {
    clearTimeout(blinkTimer);
    blinkTimer = setTimeout(function () {
      if (!speaking) { blinkOn = true; }
      setTimeout(function () { blinkOn = false; scheduleBlink(); }, 180);
    }, 2600 + Math.random() * 3200);
  }

  function teardown() {
    stopCamera();
    clearTimeout(blinkTimer); blinkTimer = null;
    if (armTimer) { clearTimeout(armTimer); armTimer = null; }
    if (rafId) { cancelAnimationFrame(rafId); rafId = 0; }
    if (vrm) {
      try { scene.remove(vrm.scene); } catch (e) {}
      vrm.scene.traverse(function (o) {
        if (o.geometry) { try { o.geometry.dispose(); } catch (e) {} }
        var mats = o.material ? (Array.isArray(o.material) ? o.material : [o.material]) : [];
        mats.forEach(function (m) {
          if (!m) return;
          Object.keys(m).forEach(function (k) {
            var val = m[k];
            if (val && val.isTexture) { try { val.dispose(); } catch (e) {} }
          });
          try { m.dispose(); } catch (e) {}
        });
      });
      vrm = null;
    }
    if (renderer) { try { renderer.dispose(); } catch (e) {} renderer = null; }
    exprMap = {}; boneCache = {};
    lookTX = lookTY = lookX = lookY = bodyTarget = bodyX = 0;
    touchActive = false;
    built = false; currentDir = null; currentFile = null;
  }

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
      if (w > 0) cameraPose({ x: sx / w / 160 * 2 - 1, y: -(sy / w / 120 * 2 - 1) });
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

  // 嘴型节奏：优先实时音量包络，无包络输入时回落正弦节奏模拟
  var mt = 0;
  setInterval(function () {
    if (!speaking) { mouthT = Math.max(0, mouthT - 0.08); envLevel = null; return; }
    var useEnv = envLevel != null && (Date.now() - envAt < 160) && envLevel > 0.03;
    if (useEnv) {
      mouthT += (envLevel - mouthT) * 0.5;
    } else {
      mt += 0.18;
      var v = 0.45 + 0.33 * Math.sin(mt) + 0.12 * Math.sin(mt * 3.1);
      mouthT = Math.max(0.05, Math.min(1, v));
    }
  }, 60);

  return {
    active: function () { return !!(built && getCanvas() && getCanvas().style.display !== 'none'); },

    show: function (dir, file) {
      var cv = getCanvas();
      if (cv) cv.style.display = 'block';
      if (built && currentDir === dir && currentFile === file) { fit(); if (!rafId) rafId = requestAnimationFrame(loop); return Promise.resolve(true); }
      if (built) teardown();
      if (loading) return Promise.resolve(false);
      currentDir = dir; currentFile = file;
      loading = true;
      return ensureLibs().then(function () {
        initRenderer();
        return loadModel();
      }).then(function () {
        built = true; loading = false;
        if (!rafId) rafId = requestAnimationFrame(loop);
        return true;
      }).catch(function (e) {
        loading = false;
        console.log('VRM_FAIL ' + (e && e.message));
        teardown();
        if (window.__onModelFail) window.__onModelFail();
        return false;
      });
    },

    hide: function () {
      var cv = getCanvas();
      if (cv) cv.style.display = 'none';
      speaking = false; mouthT = 0; mouthN = 0; envLevel = null;
      stopCamera();
      if (rafId) { cancelAnimationFrame(rafId); rafId = 0; }
    },

    speak: function (on) { speaking = !!on; if (!on) mouthT = 0; },

    setMood: function (m) { mood = m || 'calm'; applyMood(); },

    gesture: function (n) {
      // 一期未接入动作文件（VRMA）：挥手降级为短暂表情 + 手臂骨轻摆，缺骨则静默；手臂短时回弹
      if (!vrm) return;
      if (n === 'wave') {
        applyMood();
        var arm = bone('rightUpperArm') || bone('leftUpperArm');
        if (arm) {
          arm.rotation.z = 0.5;
          if (armTimer) clearTimeout(armTimer);
          armTimer = setTimeout(function () { if (arm) arm.rotation.z = 0; }, 600);
        }
      }
    },
    motions: function () { return vrm ? ['wave'] : []; },
    expressions: function () { return Object.keys(exprMap || {}); },

    tap: function (nx, ny) {
      if (!vrm) return;
      touchActive = false;
      // 上半身为头部：害羞/开心一下；下半身为身体轻摆
      if (typeof ny === 'number' && ny < -0.15) this.setMood('embarrassed');
      else this.gesture('wave');
    },

    drag: function (nx, ny, down) {
      if (!vrm) return;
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
      if (on) {
        if (camOn) return Promise.resolve(true);
        camOn = true;
        return startCamera();
      }
      stopCamera();
      return Promise.resolve(false);
    },

    ready: function () { return built; },
    refit: function () { fit(); }
  };
})();
