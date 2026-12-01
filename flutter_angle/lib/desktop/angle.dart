import '../shared/render_worker.dart';
import 'package:flutter_angle/flutter_angle.dart';

import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';
import 'package:dylib/dylib.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';
import 'package:flutter_angle/shared/console.dart';
import 'lib_egl.dart';

class FlutterAngleTexture {
  final int textureId;
  late int rboId;
  Pointer<Void>? surfaceId;
  late int fboId;
  late int depth;
  late AngleOptions options;
  late final FlutterAngle _flutterAngle;

  // iOS and macOS: the IOSurface the texture shows is a pbuffer bound to a GL
  // texture, drawn into through an FBO. See FlutterAngle._attachIOSurface.
  Pointer<Void>? _boundSurface;
  int _boundColorTexture = 0;
  int _resolveFbo = 0;
  int _msaaColor = 0;
  int _depthStencil = 0;

  LibOpenGLES get rawOpenGl {
    return _flutterAngle._rawOpenGl;
  }

  FlutterAngleTexture(
    FlutterAngle flutterAngle,
    this.textureId,
    this.rboId,
    this.fboId,
    this.depth,
    this.options
  ) {
    _flutterAngle = flutterAngle;
  }

  FlutterAngleTexture.fromSurface(
    FlutterAngle flutterAngle,
    this.textureId,
    this.surfaceId,
    this.options
  ) {
    rboId = 0;
    fboId = 0;
    _flutterAngle = flutterAngle;
  }
  
  Map<String, int> toMap() {
    return {
      'textureId': textureId,
      'rbo': rboId,
    };
  }

  RenderingContext getContext() {
    assert(_flutterAngle._baseAppContext != nullptr, "OpenGL isn't initialized! Please call FlutterAngle.initOpenGL");
    // Read at call time, so that null binds the FBO of the texture that is
    // active now. The surface paths never set one, so 0 is used there.
    return RenderingContext.create(_flutterAngle._rawOpenGl, options.width, options.height, false, () => _flutterAngle._activeFramebuffer ?? 0);
  }

  /// Whenever you finished your rendering you have to call this function to signal
  /// the Flutterengine that it can display the rendering
  /// Despite this being an asyc function it probably doesn't make sense to await it
  Future<void> signalNewFrameAvailable() async {
    await _flutterAngle.updateTexture(this);
  }

  /// As you can have multiple Texture objects, but WebGL allways draws in the currently
  /// active one you have to call this function if you use more than one Textureobject before
  /// you can start rendering on it. If you forget it you will render into the wrong Texture.
  void activate() {
    _flutterAngle.activateTexture(this);
    //_flutterAngle._rawOpenGl.glViewport(0, 0, options.width, options.height);
  }
}

class FlutterAngle {
  final MethodChannel _channel = const MethodChannel('flutter_angle');
  LibOpenGLES? _libOpenGLES;
  EGL? _libEGL;
  Pointer<Void> _display = nullptr;
  late Pointer<Void> _eglConfig;
  Pointer<Void> _baseAppContext = nullptr;
  Pointer<Void> _pluginContext = nullptr;
  Pointer<Void> _dummySurface = nullptr;
  // iOS and macOS: a 1x1 pbuffer that keeps the context current. Nothing is
  // drawn into it; each texture draws into its own FBO.
  Pointer<Void> _appleSurface = nullptr;
  int? _activeFramebuffer;
  RenderWorker? _worker;

  bool _useAngle = false;
  bool _isApple = false;
  bool _useSurface = false;
  bool _isRBO = true;
  bool _disposed = false;

  LibOpenGLES get _rawOpenGl {
    if (_libOpenGLES == null) {
      if (Platform.isWindows) {
        _libOpenGLES = LibOpenGLES(DynamicLibrary.open(resolveDylibPath('libGLESv2')));
      } 
      else if (Platform.isAndroid) {
        if (_useAngle) {
          _libOpenGLES = LibOpenGLES(DynamicLibrary.open('libGLESv2_angle.so'));
        } 
        else {
          _libOpenGLES = LibOpenGLES(DynamicLibrary.open('libGLESv3.so'),false);
        }
      } 
      else {
        _libOpenGLES = LibOpenGLES(DynamicLibrary.process());
      }
    }
    return _libOpenGLES!;
  }

  // Next stepps:
  // * test on all plaforms
  // * mulitple textures on Android and the other OSs
  Future<void> init([bool useDebugContext = false, bool useAngle = true]) async {
    if (_display != nullptr) return;

    _isApple = Platform.isIOS || Platform.isMacOS;
    _useAngle = useAngle;
    
    // Initialize native part of he plugin
    late final dynamic result;
    if (Platform.isAndroid && _useAngle) {
      result = await _channel.invokeMethod('initOpenGLAngle');
      _useAngle = result['forceOpengl'] == null?_useAngle:!result['forceOpengl'];
      angleConsole.info("Force Opengl: ${result['forceOpengl']}");
    }
    else {
      _useAngle = false;
      result = await _channel.invokeMethod('initOpenGL');

      if(_isApple){
        _isApple = result['isSimulator'] == null?_isApple:!result['isSimulator'];
      }
    }

    _libEGL = EGL(useAngle: _useAngle);
    angleConsole.info(result);

    if (result == null) {
      throw EglException('Plugin.initOpenGL didn\'t return anything. Something is really wrong!');
    }

    if (Platform.isWindows || Platform.isLinux || (Platform.isAndroid && !_useAngle)) {
      final pluginContextAdress = result['context'] ?? result['openGLContext'];
      if (pluginContextAdress == null) {
        throw EglException('Plugin.initOpenGL didn\'t return a Context. Something is really wrong!');
      }

      _pluginContext = Pointer<Void>.fromAddress(pluginContextAdress);
    }

    if(Platform.isAndroid && !_useAngle){
      final dummySurfacePointer = result['dummySurface'] as int?;
      if (dummySurfacePointer == null) {
        throw EglException('Plugin.initOpenGL didn\'t return a dummy surface. Something is really wrong!');
      }
      _dummySurface = Pointer<Void>.fromAddress(dummySurfacePointer);
    }

    /// Init OpenGL on the Dart side too
    _display = _libEGL!.eglGetDisplay();
    final initializeResult = _libEGL!.eglInitialize(_display);

    angleConsole.info('EGL version: $initializeResult');

    late final Map<EglConfigAttribute, int> eglAttributes;

    /// In case the plugin returns its selected EGL config we use it.
    /// Finally this should be how all platforms behave. Till all platforms
    /// support this we leave this check here
    final eglConfigId = (result is Map && result.containsKey('eglConfigId'))? result['eglConfigId'] as int?: null;
    if (eglConfigId != null) {
      eglAttributes = {EglConfigAttribute.configId: eglConfigId,};
    } 
    else {
      eglAttributes = {
        EglConfigAttribute.renderableType: EglValue.openglEs3Bit.toIntValue(),
        EglConfigAttribute.redSize: 8,
        EglConfigAttribute.greenSize: 8,
        EglConfigAttribute.blueSize: 8,
        EglConfigAttribute.alphaSize: 8,
        EglConfigAttribute.depthSize: 24,
        EglConfigAttribute.samples: 4,
        EglConfigAttribute.stencilSize: 8,
      };
    }

    final chooseConfigResult = _libEGL!.eglChooseConfig(
      _display,
      attributes: eglAttributes,
      maxConfigs: 1,
    );
    eglAttributes.clear();
    _eglConfig = chooseConfigResult[0];

    _baseAppContext = _libEGL!.eglCreateContext(
      _display, 
      _eglConfig,
      shareContext: _pluginContext == nullptr?null:_pluginContext,
      contextClientVersion: 3,
      isDebugContext: useDebugContext && !Platform.isAndroid
    );

    if(!_isApple){
      /// bind context to this thread. All following OpenGL calls from this thread will use this context
      _libEGL!.eglMakeCurrent(_display, _dummySurface, _dummySurface, _baseAppContext);
    
      if (useDebugContext && Platform.isWindows) {
        _rawOpenGl.glEnable(GL_DEBUG_OUTPUT);
        _rawOpenGl.glEnable(GL_DEBUG_OUTPUT_SYNCHRONOUS);
      }
    }
  }

  /// For iOS only: Creates an EGL surface from an IOSurface pointer
  Pointer<Void>? _createEGLSurfaceFromIOSurface(Pointer<Void> ioSurfacePtr, int width, int height) {
    if (!_isApple) return null;

    final textureTarget = _libEGL!.getTextureTarget(_display, _eglConfig);

    final surfaceAttribs = calloc<Int32>(20);
    int i = 0;
    surfaceAttribs[i++] = EGL_WIDTH;
    surfaceAttribs[i++] = width;
    surfaceAttribs[i++] = EGL_HEIGHT;
    surfaceAttribs[i++] = height;
    surfaceAttribs[i++] = EGL_IOSURFACE_PLANE_ANGLE;
    surfaceAttribs[i++] = 0;
    surfaceAttribs[i++] = EGL_TEXTURE_TARGET;
    surfaceAttribs[i++] = textureTarget;
    surfaceAttribs[i++] = EGL_TEXTURE_INTERNAL_FORMAT_ANGLE;
    surfaceAttribs[i++] = GL_BGRA_EXT;
    surfaceAttribs[i++] = EGL_TEXTURE_FORMAT;
    surfaceAttribs[i++] = EGL_TEXTURE_RGBA;
    surfaceAttribs[i++] = EGL_TEXTURE_TYPE_ANGLE;
    surfaceAttribs[i++] = GL_UNSIGNED_BYTE;
    surfaceAttribs[i++] = EGL_NONE;

    Pointer<Void>? macIosSurface;
    try {
      macIosSurface = _libEGL!.eglCreatePbufferFromClientBuffer(
        _display,
        EGL_IOSURFACE_ANGLE, // 0x3454
        ioSurfacePtr,
        _eglConfig,
        surfaceAttribs
      );

      angleConsole.info("Successfully created EGL surface from IOSurface");
    } catch (e) {
      angleConsole.error("Failed to create EGL surface from IOSurface: $e");
      macIosSurface = nullptr;
    } finally {
      calloc.free(surfaceAttribs);
    }

    return macIosSurface;
  }
  Pointer<Void>? _createEGLSurfaceFromD3DSurface(Pointer<Void> d3dSurfacePtr, int width, int height){
    if (!Platform.isWindows) return null;

    final textureTarget = _libEGL!.getTextureTarget(_display, _eglConfig);

    final surfaceAttribs = calloc<Int32>(20);
    int i = 0;
    surfaceAttribs[i++] = EGL_WIDTH;
    surfaceAttribs[i++] = width;
    surfaceAttribs[i++] = EGL_HEIGHT;
    surfaceAttribs[i++] = height;
    surfaceAttribs[i++] = EGL_TEXTURE_TARGET;
    surfaceAttribs[i++] = textureTarget;
    surfaceAttribs[i++] = EGL_TEXTURE_FORMAT;
    surfaceAttribs[i++] = EGL_TEXTURE_RGBA;
    surfaceAttribs[i++] = EGL_NONE;

    Pointer<Void>? d3dSurface;
    try {
      d3dSurface = _libEGL!.eglCreatePbufferFromClientBuffer(
        _display,
        EGL_D3D_TEXTURE_2D_SHARE_HANDLE_ANGLE,
        d3dSurfacePtr,
        _eglConfig,
        surfaceAttribs
      );

      if (d3dSurface != nullptr) {
        // Immediately make the surface current to initialize it properly
        try {
          _libEGL!.eglMakeCurrent(_display, d3dSurface, d3dSurface, _baseAppContext);
          angleConsole.info("Successfully made EGL surface current from D3DSurface");
        } catch (e) {
          angleConsole.error("Failed to make EGL surface current: $e");
          return null;
        }
      }

      angleConsole.info("Successfully created EGL surface from D3DSurface");
    } catch (e) {
      angleConsole.error("Failed to create EGL surface from D3DSurface: $e");
      d3dSurface = nullptr;
    } finally {
      calloc.free(surfaceAttribs);
    }

    return d3dSurface;
  }
  int _createFBOTexture(int rboId, int width, int height){    
    angleConsole.info(_rawOpenGl.glGetError());
    _rawOpenGl.glActiveTexture(WebGL.TEXTURE0);

    _initRenderbuffer(rboId);

    var frameBufferCheck = _rawOpenGl.glCheckFramebufferStatus(GL_FRAMEBUFFER);
    if (frameBufferCheck != GL_FRAMEBUFFER_COMPLETE) {
      angleConsole.error("Framebuffer (color) check failed: $frameBufferCheck");
    }

    _rawOpenGl.glViewport(0, 0, width, height);

    Pointer<Uint32> depthBuffer = calloc();
    _rawOpenGl.glGenRenderbuffers(1, depthBuffer.cast());
    _rawOpenGl.glBindRenderbuffer(GL_RENDERBUFFER, depthBuffer.value);
    _rawOpenGl.glRenderbufferStorage(GL_RENDERBUFFER, GL_DEPTH24_STENCIL8, width, height);
    _rawOpenGl.glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_DEPTH_ATTACHMENT, GL_RENDERBUFFER, depthBuffer.value);
    _rawOpenGl.glBindRenderbuffer(GL_RENDERBUFFER, 0);

    frameBufferCheck = _rawOpenGl.glCheckFramebufferStatus(GL_FRAMEBUFFER);
    if (frameBufferCheck != GL_FRAMEBUFFER_COMPLETE) {
      angleConsole.error("Framebuffer (depth) check failed: $frameBufferCheck");
    }
    final value = depthBuffer.value;

    calloc.free(depthBuffer);

    return value;
  }

  void _initRenderbuffer(int rboId) {
    if (!_isRBO) {
      _rawOpenGl.glBindTexture(GL_TEXTURE_2D, rboId);
      _rawOpenGl.glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0,GL_TEXTURE_2D, rboId, 0);
    } 
    else {
      _rawOpenGl.glBindRenderbuffer(GL_RENDERBUFFER, rboId);
      _rawOpenGl.glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, rboId);
    }
    _rawOpenGl.glBindRenderbuffer(GL_RENDERBUFFER, 0);
  }
  void _resizeDepthRenderbuffer(int depthRenderbuffer, int newWidth, int newHeight) {
    _rawOpenGl.glBindRenderbuffer(GL_RENDERBUFFER, depthRenderbuffer);
    _rawOpenGl.glRenderbufferStorage(GL_RENDERBUFFER, GL_DEPTH24_STENCIL8, newWidth, newHeight);
    _rawOpenGl.glBindRenderbuffer(GL_RENDERBUFFER, 0);
  }
  
  Future<FlutterAngleTexture> createTexture(AngleOptions options) async {
    final height = (options.height * options.dpr).toInt();
    final width = (options.width * options.dpr).toInt();
    late final dynamic result;

    result = await _channel.invokeMethod(_useAngle?'createTextureAngle':'createTexture', {
      "width": width,
      "height": height,
      "useSurfaceProducer": options.useSurfaceProducer,
      "antialias": options.antialias
    });

    if (Platform.isAndroid) {
      _useSurface = true;
      final newTexture = FlutterAngleTexture.fromSurface(
        this,
        result['textureId']! as int,
        Pointer.fromAddress(result['surface'] as int? ?? 0),
        options
      );
      _rawOpenGl.glViewport(0, 0, width, height);

      if (!options.customRenderer) {
        _worker = RenderWorker(newTexture);
      }

      return newTexture;
    }
    else if (_isApple) {
      _useSurface = true;
      // The IOSurface is not made the draw surface: it is drawn into through
      // an FBO, with only a 1x1 pbuffer current. See _attachIOSurface.
      final newTexture = FlutterAngleTexture.fromSurface(
        this,
        result['textureId']! as int,
        nullptr,
        options
      );

      final surfacePointer = (result['surfacePointer'] as int?) ?? 0;
      if (surfacePointer == 0 || !_attachIOSurface(newTexture, Pointer<Void>.fromAddress(surfacePointer), width, height, antialias: options.antialias)) {
        angleConsole.error("Failed to attach the IOSurface to the texture");
      }

      _rawOpenGl.glViewport(0, 0, width, height);

      if (!options.customRenderer) {
        _worker = RenderWorker(newTexture);
      }

      return newTexture;
    }
    else if (Platform.isWindows && options.useSurfaceProducer) {
      _useSurface = true;
      // Create the EGL surface from D3DSurface before creating the texture object
      Pointer<Void>? d3dSurface;
      if (result.containsKey('surfacePointer')) {
        final surfacePointer = result['surfacePointer'] as int;
        if (surfacePointer != 0) {
          final d3dSurfacePtr = Pointer<Void>.fromAddress(surfacePointer);
          d3dSurface = _createEGLSurfaceFromD3DSurface(d3dSurfacePtr, width, height);
          if (d3dSurface == null) {
            angleConsole.info("Failed to create EGL surface from D3DSurface");
          } else {
            angleConsole.info("Successfully created EGL surface from D3DSurface");
          }
        }
      }

      final newTexture = FlutterAngleTexture.fromSurface(
        this,
        result['textureId']! as int,
        d3dSurface, // We'll use an D3DSurface instead
        options
      );
      _rawOpenGl.glViewport(0, 0, width, height);

      if (!options.customRenderer) {
        _worker = RenderWorker(newTexture);
      }

      return newTexture;
    }
    else{
      Pointer<Uint32> fbo = calloc();
      _rawOpenGl.glGenFramebuffers(1, fbo);
      _rawOpenGl.glBindFramebuffer(GL_FRAMEBUFFER, fbo.value);

      final int rbo = (result['openglTexture'] as int?) ?? (result['rbo'] as int?) ?? 0;
      if(result['openglTexture'] != null){
        _isRBO = false;
      }

      final value = _createFBOTexture(rbo, width, height);

      final newTexture = FlutterAngleTexture(
        this,
        result['textureId']! as int,
        rbo,
        fbo.value,
        value,
        options
      );

      angleConsole.info(newTexture.toMap());
      _rawOpenGl.glViewport(0, 0, width, height);

      if (!options.customRenderer) {
        _worker = RenderWorker(newTexture);
      }

      _activeFramebuffer = fbo.value;
      calloc.free(fbo);

      _rawOpenGl.glBindFramebuffer(GL_FRAMEBUFFER, 0);

      return newTexture;
    }
  }

  Future<void> resize(FlutterAngleTexture texture, AngleOptions options) async{
    if(_disposed || Platform.isAndroid) return;
    
    final height = (options.height * options.dpr).toInt();
    final width = (options.width * options.dpr).toInt();
    
    final result = await _channel.invokeMethod('resizeTexture', {
      "width": width,
      "height": height,
      "textureId": texture.textureId,
    });

    if(_useSurface && _isApple){
      final surfacePointer = result['surfacePointer'] as int;
      if(!_attachIOSurface(texture, Pointer<Void>.fromAddress(surfacePointer), width, height, antialias: options.antialias)){
        // The texture keeps drawing into its previous target.
        return;
      }
    }
    else if(_useSurface){
      final surfacePointer = result['surfacePointer'] as int;
      final surfacePtr = Pointer<Void>.fromAddress(surfacePointer);
      final oldSurface = texture.surfaceId;
      final newSurface = _createEGLSurfaceFromD3DSurface(surfacePtr, width, height);
      // If no new surface was made, keep the old one: it is still a valid
      // surface, and deleteTexture can still destroy it later.
      if(newSurface != null && newSurface != nullptr){
        texture.surfaceId = newSurface;
        _libEGL!.eglMakeCurrent(_display, newSurface, newSurface, _baseAppContext);
        // ANGLE keeps the old D3D texture alive until its surface is
        // destroyed. Destroy it only after the new surface is current.
        if(oldSurface != null && oldSurface != nullptr && oldSurface != newSurface){
          _libEGL!.eglDestroySurface(_display, oldSurface);
        }
      }
    }
    else if(result != null){
      final int rbo = (result['openglTexture'] as int?) ?? (result['rbo'] as int?) ?? 0;
      _initRenderbuffer(rbo);
      _resizeDepthRenderbuffer(texture.depth, width, height);
      texture.rboId = rbo;
    }

    texture.options = options;
  }
  /// iOS and macOS: makes the context current with a 1x1 pbuffer, made on
  /// first use. All drawing goes to the FBO of a texture, so the context needs
  /// a surface only to be current. On these platforms the context is never
  /// made current with another surface, so it is left alone when it is
  /// current already: activateTexture runs on every frame.
  void _makeAppleSurfaceCurrent(){
    if(_appleSurface == nullptr){
      _appleSurface = _libEGL!.eglCreatePbufferSurface(_display, _eglConfig, attributes: {
        EglSurfaceAttributes.width: 1,
        EglSurfaceAttributes.height: 1,
      });
    }
    else if(_libEGL!.eglGetCurrentContext() == _baseAppContext){
      return;
    }
    _libEGL!.eglMakeCurrent(_display, _appleSurface, _appleSurface, _baseAppContext);
  }

  /// Points [texture] at an IOSurface, on iOS and macOS: when the texture is
  /// created, and again after each resize.
  ///
  /// The pbuffer made from the IOSurface is never made the draw surface.
  /// ANGLE's Metal backend draws into the IOSurface of the first such pbuffer
  /// made current on a context, but a later one made current on the same
  /// context renders to a surface whose pixels never reach its IOSurface, so
  /// the Flutter texture showed only black after any resize. Instead the
  /// pbuffer is bound to a GL texture (the use EGL_ANGLE_iosurface_client_buffer
  /// is meant for), and the texture's FBO draws into it, while a 1x1 pbuffer
  /// keeps the context current. The IOSurface is then the only full-size
  /// target besides the FBO's own buffers: a multisampled pbuffer would add a
  /// second set of multisampled colour and depth buffers of its own.
  ///
  /// When [antialias] is set and the EGL config is multisampled, the FBO
  /// renders into multisampled renderbuffers with the same sample count, and
  /// [updateTexture] resolves them into the IOSurface, so the output stays
  /// antialiased. Without [antialias] the FBO draws straight into the
  /// IOSurface: the config is always chosen with samples, so this is the only
  /// place `antialias: false` takes effect on Apple platforms. It also keeps
  /// the FBO single-sampled, which glBlitFramebuffer requires of a draw
  /// framebuffer.
  ///
  /// The pbuffer and GL texture of the previous IOSurface are released.
  /// Returns false, and leaves [texture] as it was, when the new target cannot
  /// be made.
  bool _attachIOSurface(FlutterAngleTexture texture, Pointer<Void> ioSurfacePtr, int width, int height, {required bool antialias}){
    _makeAppleSurfaceCurrent();

    final surface = _createEGLSurfaceFromIOSurface(ioSurfacePtr, width, height);
    if(surface == null || surface == nullptr){
      angleConsole.error("Failed to create an EGL surface from the IOSurface");
      return false;
    }

    final target = _libEGL!.getTextureTarget(_display, _eglConfig) == EGL_TEXTURE_RECTANGLE_ANGLE
      ? GL_TEXTURE_RECTANGLE
      : GL_TEXTURE_2D;
    final id = calloc<Uint32>();
    try{
      _rawOpenGl.glGenTextures(1, id);
      final colorTexture = id.value;
      _rawOpenGl.glBindTexture(target, colorTexture);
      _rawOpenGl.glTexParameteri(target, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
      _rawOpenGl.glTexParameteri(target, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
      if(_libEGL!.eglBindTexImage(_display, surface, EGL_BACK_BUFFER) == 0){
        _rawOpenGl.glBindTexture(target, 0);
        _rawOpenGl.glDeleteTextures(1, Uint32List.fromList([colorTexture]));
        _libEGL!.eglDestroySurface(_display, surface);
        angleConsole.error("eglBindTexImage failed for the IOSurface");
        return false;
      }
      _rawOpenGl.glBindTexture(target, 0);

      if(texture._resolveFbo == 0){
        _rawOpenGl.glGenFramebuffers(1, id);
        texture._resolveFbo = id.value;
      }
      _rawOpenGl.glBindFramebuffer(GL_FRAMEBUFFER, texture._resolveFbo);
      _rawOpenGl.glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, target, colorTexture, 0);

      final samples = antialias ? _libEGL!.eglGetConfigAttrib(_display, _eglConfig, EglConfigAttribute.samples) : 0;
      if(samples == 0 && texture.fboId != 0 && texture.fboId != texture._resolveFbo){
        // Antialias was switched off: free the multisampled FBO and colour buffer.
        _rawOpenGl.glDeleteFramebuffers(1, Uint32List.fromList([texture.fboId]));
        if(texture._msaaColor != 0){
          _rawOpenGl.glDeleteRenderbuffers(1, Uint32List.fromList([texture._msaaColor]));
          texture._msaaColor = 0;
        }
      }
      if(samples > 0){
        // Render into multisampled renderbuffers; updateTexture resolves them.
        if(texture.fboId == 0 || texture.fboId == texture._resolveFbo){
          _rawOpenGl.glGenFramebuffers(1, id);
          texture.fboId = id.value;
        }
        if(texture._msaaColor == 0){
          _rawOpenGl.glGenRenderbuffers(1, id);
          texture._msaaColor = id.value;
        }
        _rawOpenGl.glBindRenderbuffer(GL_RENDERBUFFER, texture._msaaColor);
        _rawOpenGl.glRenderbufferStorageMultisample(GL_RENDERBUFFER, samples, GL_RGBA8, width, height);
      }
      else{
        texture.fboId = texture._resolveFbo;
      }
      if(texture._depthStencil == 0){
        _rawOpenGl.glGenRenderbuffers(1, id);
        texture._depthStencil = id.value;
      }
      _rawOpenGl.glBindRenderbuffer(GL_RENDERBUFFER, texture._depthStencil);
      if(samples > 0){
        _rawOpenGl.glRenderbufferStorageMultisample(GL_RENDERBUFFER, samples, GL_DEPTH24_STENCIL8, width, height);
      }
      else{
        _rawOpenGl.glRenderbufferStorage(GL_RENDERBUFFER, GL_DEPTH24_STENCIL8, width, height);
      }
      _rawOpenGl.glBindRenderbuffer(GL_RENDERBUFFER, 0);

      _rawOpenGl.glBindFramebuffer(GL_FRAMEBUFFER, texture.fboId);
      if(samples > 0){
        _rawOpenGl.glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, texture._msaaColor);
      }
      _rawOpenGl.glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_DEPTH_STENCIL_ATTACHMENT, GL_RENDERBUFFER, texture._depthStencil);
      final status = _rawOpenGl.glCheckFramebufferStatus(GL_FRAMEBUFFER);
      if(status != GL_FRAMEBUFFER_COMPLETE){
        angleConsole.error("IOSurface framebuffer incomplete: 0x${status.toRadixString(16)}");
      }

      // Release the previous target only now that the new one is in place.
      _releaseBoundSurface(texture);
      texture._boundSurface = surface;
      texture._boundColorTexture = colorTexture;

      _activeFramebuffer = texture.fboId;
      _rawOpenGl.glViewport(0, 0, width, height);
      return true;
    }
    finally{
      calloc.free(id);
    }
  }

  /// Releases the pbuffer and GL texture that [texture] draws into, if any.
  void _releaseBoundSurface(FlutterAngleTexture texture){
    final surface = texture._boundSurface;
    if(surface != null && surface != nullptr){
      _libEGL!.eglReleaseTexImage(_display, surface, EGL_BACK_BUFFER);
      _libEGL!.eglDestroySurface(_display, surface);
    }
    if(texture._boundColorTexture != 0){
      _rawOpenGl.glDeleteTextures(1, Uint32List.fromList([texture._boundColorTexture]));
    }
    texture._boundSurface = null;
    texture._boundColorTexture = 0;
  }

  /// Copies the multisampled FBO of [texture] into its IOSurface, and submits
  /// the frame.
  void _resolveIOSurface(FlutterAngleTexture texture){
    if(texture.fboId != texture._resolveFbo){
      final width = (texture.options.width*texture.options.dpr).toInt();
      final height = (texture.options.height*texture.options.dpr).toInt();
      // The scissor test applies to a blit; the renderer may leave it enabled.
      final scissor = _rawOpenGl.glIsEnabled(GL_SCISSOR_TEST) != 0;
      if(scissor) _rawOpenGl.glDisable(GL_SCISSOR_TEST);
      _rawOpenGl.glBindFramebuffer(GL_READ_FRAMEBUFFER, texture.fboId);
      _rawOpenGl.glBindFramebuffer(GL_DRAW_FRAMEBUFFER, texture._resolveFbo);
      _rawOpenGl.glBlitFramebuffer(0, 0, width, height, 0, 0, width, height, GL_COLOR_BUFFER_BIT, GL_NEAREST);
      _rawOpenGl.glBindFramebuffer(GL_FRAMEBUFFER, texture.fboId);
      if(scissor) _rawOpenGl.glEnable(GL_SCISSOR_TEST);
    }
    _rawOpenGl.glFlush();
  }

  /// Deletes the GL objects of an iOS or macOS texture, and its pbuffer.
  void _deleteIOSurfaceTarget(FlutterAngleTexture texture){
    _makeAppleSurfaceCurrent();
    _releaseBoundSurface(texture);
    _rawOpenGl.glBindFramebuffer(GL_FRAMEBUFFER, 0);
    final framebuffers = <int>{texture.fboId, texture._resolveFbo}..remove(0);
    if(framebuffers.isNotEmpty){
      _rawOpenGl.glDeleteFramebuffers(framebuffers.length, Uint32List.fromList(framebuffers.toList()));
    }
    final renderbuffers = <int>{texture._msaaColor, texture._depthStencil}..remove(0);
    if(renderbuffers.isNotEmpty){
      _rawOpenGl.glDeleteRenderbuffers(renderbuffers.length, Uint32List.fromList(renderbuffers.toList()));
    }
    if(_activeFramebuffer == texture.fboId){
      _activeFramebuffer = null;
    }
    texture.fboId = 0;
    texture._resolveFbo = 0;
    texture._msaaColor = 0;
    texture._depthStencil = 0;
  }

  void updateSource(FlutterAngleTexture texture, [WebGLTexture? sourceTexture]) async {
    if(_disposed) return;
    if (sourceTexture != null) {
      _rawOpenGl.glClearColor(0.0, 0.0, 0.0, 0.0);
      _rawOpenGl.glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT | GL_STENCIL_BUFFER_BIT);
      _rawOpenGl.glViewport(0, 0, (texture.options.width*texture.options.dpr).toInt(),( texture.options.height*texture.options.dpr).toInt());
      _worker?.renderTexture(sourceTexture, isFBO: Platform.isAndroid);
      _rawOpenGl.glFinish();
    }
  }

  Future<void> updateTexture(FlutterAngleTexture texture, [WebGLTexture? sourceTexture]) async {
    if(_disposed) return;
    updateSource(texture,sourceTexture);
    

    // If we have an iOS EGL surface created from IOSurface, use it
    if (_isApple && texture._resolveFbo != 0) {
      _resolveIOSurface(texture);
    }
    else if (_useSurface && texture.surfaceId != nullptr) {
      _libEGL!.eglSwapBuffers(_display, texture.surfaceId!);
    }
    else{
      _rawOpenGl.glFlush();
      _rawOpenGl.glBindFramebuffer(GL_FRAMEBUFFER, 0);
      assert(_activeFramebuffer != null, 'There is no active FlutterGL Texture to update');
    }

    if (!Platform.isAndroid) {
      if (Platform.isLinux || Platform.isWindows) {
        _channel.invokeMethod('textureFrameAvailable', {"textureId": texture.textureId});
      } 
      else {
        // Do not wait for the reply: it carries no data, and waiting holds
        // up the caller each frame. Channel messages still arrive in order.
        unawaited(_channel.invokeMethod('textureFrameAvailable', {"textureId": texture.textureId}).catchError((Object error) {
          angleConsole.error('textureFrameAvailable failed: $error');
        }));
      }
    }
  }

  Future<void> deleteTexture(FlutterAngleTexture texture,[bool releaseAll = true]) async {
    if (Platform.isAndroid) {
      if (!releaseAll) return;
      // The plugin destroys the EGL surface and then releases its window, so
      // the surface must not be current then. Only this context makes it
      // current: if this context is current, go back to the surface that
      // init() made current.
      try {
        if (!_disposed && texture.surfaceId != nullptr && _libEGL!.eglGetCurrentContext() == _baseAppContext) {
          _libEGL!.eglMakeCurrent(_display, _dummySurface, _dummySurface, _baseAppContext);
        }
      } catch (e) {
        angleConsole.warning('deleteTexture: could not release the surface: $e');
      }
      texture.surfaceId = nullptr;
      await _channel.invokeMethod('deleteTexture', {"textureId": texture.textureId});
      return;
    }

    if (_isApple) {
      if (!_disposed) _deleteIOSurfaceTarget(texture);
      if (releaseAll) {
        await _channel.invokeMethod('deleteTexture',{"textureId": texture.textureId});
      }
      return;
    }

    if(_useSurface && texture.surfaceId != nullptr){
      _libEGL!.eglMakeCurrent(_display, texture.surfaceId!, texture.surfaceId!, _baseAppContext);
      _libEGL!.eglDestroySurface(_display, texture.surfaceId!);
      texture.surfaceId = nullptr;
    }

    angleConsole.warning('There is no active FlutterGL Texture to delete');

    if (_activeFramebuffer == texture.fboId && releaseAll) {
      _rawOpenGl.glBindFramebuffer(GL_FRAMEBUFFER, texture.fboId);
      if (!_isRBO){
        _rawOpenGl.glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0,GL_TEXTURE_2D, 0, 0);
      }
      else{
        _rawOpenGl.glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, 0);
      }
      _rawOpenGl.glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_DEPTH_ATTACHMENT, GL_RENDERBUFFER, 0);
      _rawOpenGl.glBindFramebuffer(GL_FRAMEBUFFER, 0);

      _rawOpenGl.glClearColor(0.0, 0.0, 0.0, 0.0);
      _rawOpenGl.glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT | GL_STENCIL_BUFFER_BIT);

      Pointer<Uint32> fbo = calloc();
      fbo.value = texture.fboId;
      _rawOpenGl.glDeleteFramebuffersPointer(1, fbo);
      calloc.free(fbo);
      _activeFramebuffer = null;

      Pointer<Uint32> depth = calloc();
      depth.value = texture.depth;
      _rawOpenGl.glDeleteRenderbuffersPointer(1, depth);
      calloc.free(depth);
    }

    if(releaseAll){
      await _channel.invokeMethod('deleteTexture',{"textureId": texture.textureId});
    }
  }

  void dispose([List<FlutterAngleTexture?>? textures]) {
    textures?.forEach((t) {
      if(t!=null){
        deleteTexture(t);
      }
      t = null;
    });
    textures?.clear();
    // The worker deletes GL buffers, so it must run before the context goes.
    _worker?.dispose();
    _worker = null;
    if(_baseAppContext != nullptr){
      // EGL only marks a current context and its surface for deletion, so
      // release ours first or both stay alive until the next init(). Linux
      // is left as before: its plugin deletes its texture later on this
      // thread with whatever context is current.
      if(!Platform.isLinux && _libEGL!.eglGetCurrentContext() == _baseAppContext){
        try {
          _libEGL!.eglMakeCurrent(_display, nullptr, nullptr, nullptr);
        } catch (e) {
          angleConsole.error("Failed to release EGL context: $e");
        }
      }
      _libEGL!.eglDestroyContext(_display, _baseAppContext);
      _baseAppContext = nullptr;
    }
    if(_appleSurface != nullptr){
      _libEGL!.eglDestroySurface(_display, _appleSurface);
      _appleSurface = nullptr;
    }

    //_libOpenGLES?.close();
    _libOpenGLES = null;
    _libEGL!.dispose();
    _disposed = true;
  }

  void activateTexture(FlutterAngleTexture texture) {
    if(_disposed) return;

    if (_isApple) {
      _makeAppleSurfaceCurrent();
    }

    _rawOpenGl.glViewport(0, 0, (texture.options.width*texture.options.dpr).toInt(),( texture.options.height*texture.options.dpr).toInt());
    _rawOpenGl.glBindFramebuffer(GL_FRAMEBUFFER, texture.fboId);

    if (_isApple) {
      _activeFramebuffer = texture.fboId;
      return;
    }

    // If we have an iOS EGL surface created from IOSurface, use it
    if (_useSurface && texture.surfaceId != nullptr) {
      _libEGL!.eglMakeCurrent(_display, texture.surfaceId!, texture.surfaceId!, _baseAppContext);
      return;
    }

    if (!_isRBO){
      _rawOpenGl.glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0,GL_TEXTURE_2D, texture.rboId, 0);
    }
    else{
      _rawOpenGl.glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, texture.rboId);
    }
    _activeFramebuffer = texture.fboId;
  }

  void printOpenGLError(String message) {
    var glGetError = _rawOpenGl.glGetError();
    if (glGetError != GL_NO_ERROR) {
      angleConsole.error('$message: $glGetError');
    }
  }
}
