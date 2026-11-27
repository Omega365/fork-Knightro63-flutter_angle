#include <jni.h>
#include <android/log.h>
#include <android/native_window_jni.h>
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl3.h>
#include <cstring>

#ifndef EGL_OPENGL_ES3_BIT_KHR
#define EGL_OPENGL_ES3_BIT_KHR 0x0040
#endif

#define LOG_TAG "angle_android_graphic_jni"
#define ALOG(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)
#define ALOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)

static EGLDisplay g_display = EGL_NO_DISPLAY;
static EGLContext g_context = EGL_NO_CONTEXT;
static EGLSurface g_pbufferSurface = EGL_NO_SURFACE;
static EGLConfig g_config = nullptr;
// g_config with MSAA, for textures created with antialias. Null when the
// device has none.
static EGLConfig g_msaaConfig = nullptr;
static char g_errorMessage[256] = {0};

static void setError(const char* err) {
    strncpy(g_errorMessage, err, sizeof(g_errorMessage) - 1);
    g_errorMessage[sizeof(g_errorMessage) - 1] = '\0';
    ALOGE("%s", err);
}

static EGLint getConfigAttrib(EGLConfig config, EGLint attribute) {
    EGLint value = 0;
    eglGetConfigAttrib(g_display, config, attribute, &value);
    return value;
}

// A multisampled default framebuffer cannot be the target of
// glBlitFramebuffer, so MSAA is only used when the texture asks for it.
// antialias is a hint, as in WebGL: without an MSAA surface, use g_config.
static EGLSurface createTextureWindowSurface(ANativeWindow* window, jboolean antialias) {
    const EGLint attribs[] = { EGL_NONE };
    if (antialias) {
        if (g_msaaConfig) {
            EGLSurface surface = eglCreateWindowSurface(g_display, g_msaaConfig, window, attribs);
            if (surface != EGL_NO_SURFACE) {
                ALOG("Window surface uses the MSAA config: %d samples",
                     getConfigAttrib(g_msaaConfig, EGL_SAMPLES));
                return surface;
            }
            ALOGE("MSAA window surface failed: EGL error 0x%x", eglGetError());
        }
        ALOG("antialias requested, but no MSAA window surface; using the default config");
    }
    EGLSurface surface = eglCreateWindowSurface(g_display, g_config, window, attribs);
    if (surface != EGL_NO_SURFACE) {
        ALOG("Window surface uses the default config: %d samples",
             getConfigAttrib(g_config, EGL_SAMPLES));
    }
    return surface;
}

extern "C" {

JNIEXPORT jboolean JNICALL
Java_org_fluttergl_flutter_1angle_FlutterAnglePlugin_init(JNIEnv* env, jclass clazz) {
    // Each FlutterAngle.init() calls this. Keep the context from an earlier
    // call while it is valid, so that it and its pbuffer are not leaked.
    // Make nothing current here: a Dart context can be current on this thread.
    if (g_display != EGL_NO_DISPLAY && g_context != EGL_NO_CONTEXT &&
        g_pbufferSurface != EGL_NO_SURFACE) {
        EGLint configId = 0;
        if (eglQueryContext(g_display, g_context, EGL_CONFIG_ID, &configId)) {
            return JNI_TRUE;
        }
    }

    // Release what an earlier call that failed left behind.
    if (g_display != EGL_NO_DISPLAY) {
        if (g_pbufferSurface != EGL_NO_SURFACE) {
            eglDestroySurface(g_display, g_pbufferSurface);
            g_pbufferSurface = EGL_NO_SURFACE;
        }
        if (g_context != EGL_NO_CONTEXT) {
            eglDestroyContext(g_display, g_context);
            g_context = EGL_NO_CONTEXT;
        }
    }

    g_display = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    if (g_display == EGL_NO_DISPLAY) {
        setError("eglGetDisplay failed");
        return JNI_FALSE;
    }

    EGLint eglVersion[2];
    if (!eglInitialize(g_display, &eglVersion[0], &eglVersion[1])) {
        setError("eglInitialize failed");
        return JNI_FALSE;
    }

    const EGLint configAttribs[] = {
            EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT_KHR,
            EGL_RED_SIZE, 8,
            EGL_GREEN_SIZE, 8,
            EGL_BLUE_SIZE, 8,
            EGL_ALPHA_SIZE, 8,
            EGL_DEPTH_SIZE, 24,
            EGL_STENCIL_SIZE, 8,
            EGL_NONE
    };

    EGLint numConfigs;
    if (!eglChooseConfig(g_display, configAttribs, &g_config, 1, &numConfigs) || numConfigs < 1) {
        setError("Failed to choose EGL config");
        return JNI_FALSE;
    }

    // Optional: without it, textures created with antialias use g_config.
    g_msaaConfig = nullptr;
    const EGLint msaaConfigAttribs[] = {
            EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT_KHR,
            EGL_RED_SIZE, 8,
            EGL_GREEN_SIZE, 8,
            EGL_BLUE_SIZE, 8,
            EGL_ALPHA_SIZE, 8,
            EGL_DEPTH_SIZE, 24,
            EGL_STENCIL_SIZE, 8,
            EGL_SAMPLE_BUFFERS, 1,
            EGL_SAMPLES, 4,
            EGL_NONE
    };
    EGLConfig msaaConfig = nullptr;
    EGLint numMsaaConfigs = 0;
    if (eglChooseConfig(g_display, msaaConfigAttribs, &msaaConfig, 1, &numMsaaConfigs) &&
        numMsaaConfigs > 0) {
        // eglMakeCurrent checks these sizes against the context's config.
        // Keep them equal to g_config's, so that a context that accepts a
        // surface without MSAA also accepts one with it.
        const EGLint sameAttribs[] = {
                EGL_RED_SIZE, EGL_GREEN_SIZE, EGL_BLUE_SIZE, EGL_ALPHA_SIZE,
                EGL_DEPTH_SIZE, EGL_STENCIL_SIZE
        };
        bool compatible = getConfigAttrib(msaaConfig, EGL_SAMPLES) > 1;
        for (EGLint attrib : sameAttribs) {
            compatible = compatible &&
                    getConfigAttrib(msaaConfig, attrib) == getConfigAttrib(g_config, attrib);
        }
        if (compatible) {
            g_msaaConfig = msaaConfig;
        }
    }
    if (g_msaaConfig) {
        ALOG("MSAA EGL config: %d samples", getConfigAttrib(g_msaaConfig, EGL_SAMPLES));
    } else {
        ALOG("No MSAA EGL config; textures created with antialias use the default config");
    }

    const EGLint contextAttribs[] = {
            EGL_CONTEXT_CLIENT_VERSION, 3,
            EGL_NONE
    };

    g_context = eglCreateContext(g_display, g_config, EGL_NO_CONTEXT, contextAttribs);
    if (g_context == EGL_NO_CONTEXT) {
        setError("Failed to create EGL context");
        return JNI_FALSE;
    }

    const EGLint surfaceAttribs[] = {
            EGL_WIDTH, 16,
            EGL_HEIGHT, 16,
            EGL_NONE
    };

    g_pbufferSurface = eglCreatePbufferSurface(g_display, g_config, surfaceAttribs);
    if (g_pbufferSurface == EGL_NO_SURFACE) {
        setError("Failed to create EGL pbuffer surface");
        return JNI_FALSE;
    }

    if (!eglMakeCurrent(g_display, g_pbufferSurface, g_pbufferSurface, g_context)) {
        setError("eglMakeCurrent failed");
        return JNI_FALSE;
    }

    const char* glVendor = (const char*)glGetString(GL_VENDOR);
    const char* glRenderer = (const char*)glGetString(GL_RENDERER);
    const char* glVersion = (const char*)glGetString(GL_VERSION);
    ALOG("OpenGL initialized: Vendor=%s, Renderer=%s, Version=%s",
         glVendor, glRenderer, glVersion);

    return JNI_TRUE;
}

JNIEXPORT void JNICALL
Java_org_fluttergl_flutter_1angle_FlutterAnglePlugin_deinit(JNIEnv* env, jclass clazz) {
    if (g_display != EGL_NO_DISPLAY) {
        eglMakeCurrent(g_display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
        if (g_pbufferSurface != EGL_NO_SURFACE) {
            eglDestroySurface(g_display, g_pbufferSurface);
            g_pbufferSurface = EGL_NO_SURFACE;
        }
        if (g_context != EGL_NO_CONTEXT) {
            eglDestroyContext(g_display, g_context);
            g_context = EGL_NO_CONTEXT;
        }
        eglTerminate(g_display);
        g_display = EGL_NO_DISPLAY;
        ALOG("OpenGL deinitialized successfully");
    }
}

JNIEXPORT jstring JNICALL
Java_org_fluttergl_flutter_1angle_FlutterAnglePlugin_getError(JNIEnv* env, jclass clazz) {
    return env->NewStringUTF(g_errorMessage);
}

JNIEXPORT jlong JNICALL
Java_org_fluttergl_flutter_1angle_FlutterAnglePlugin_getCurrentContext(JNIEnv* env, jclass clazz) {
    return reinterpret_cast<jlong>(eglGetCurrentContext());
}

JNIEXPORT jlong JNICALL
Java_org_fluttergl_flutter_1angle_FlutterAnglePlugin_createWindowSurfaceFromTexture(JNIEnv* env, jclass clazz, jobject surfaceTexture, jboolean antialias) {
    if (g_display == EGL_NO_DISPLAY || !g_config) {
        setError("EGL not initialized");
        return 0;
    }

    // Create Surface from SurfaceTexture
    jclass surfaceClass = env->FindClass("android/view/Surface");
    if (!surfaceClass) {
        setError("Failed to find Surface class");
        return 0;
    }

    jmethodID surfaceConstructor = env->GetMethodID(surfaceClass, "<init>", "(Landroid/graphics/SurfaceTexture;)V");
    if (!surfaceConstructor) {
        setError("Failed to find Surface constructor");
        return 0;
    }

    jobject surface = env->NewObject(surfaceClass, surfaceConstructor, surfaceTexture);
    if (!surface) {
        setError("Failed to create Surface");
        return 0;
    }

    // Create the EGL surface
    ANativeWindow* window = ANativeWindow_fromSurface(env, surface);
    if (!window) {
        setError("Failed to get native window");
        env->DeleteLocalRef(surface);
        env->DeleteLocalRef(surfaceClass);
        return 0;
    }

    EGLSurface eglSurface = createTextureWindowSurface(window, antialias);
    ANativeWindow_release(window);

    // Clean up Java objects
    env->DeleteLocalRef(surface);
    env->DeleteLocalRef(surfaceClass);

    if (eglSurface == EGL_NO_SURFACE) {
        setError("Failed to create window surface");
        return 0;
    }

    ALOG("Created window surface from texture: %p", eglSurface);
    return reinterpret_cast<jlong>(eglSurface);
}

// Add new method to create window surface directly from Surface object
JNIEXPORT jlong JNICALL
Java_org_fluttergl_flutter_1angle_FlutterAnglePlugin_createWindowSurfaceFromSurface(JNIEnv* env, jclass clazz, jobject surface, jboolean antialias) {
    if (g_display == EGL_NO_DISPLAY || !g_config) {
        setError("EGL not initialized");
        return 0;
    }

    // Create the EGL surface directly from Surface
    ANativeWindow* window = ANativeWindow_fromSurface(env, surface);
    if (!window) {
        setError("Failed to get native window from Surface");
        return 0;
    }

    EGLSurface eglSurface = createTextureWindowSurface(window, antialias);
    ANativeWindow_release(window);

    if (eglSurface == EGL_NO_SURFACE) {
        setError("Failed to create window surface from Surface");
        return 0;
    }

    ALOG("Created window surface from Surface: %p", eglSurface);
    return reinterpret_cast<jlong>(eglSurface);
}

JNIEXPORT void JNICALL
Java_org_fluttergl_flutter_1angle_FlutterAnglePlugin_destroyWindowSurface(JNIEnv* env, jclass clazz, jlong surface) {
    if (g_display == EGL_NO_DISPLAY || surface == 0) {
        return;
    }

    if (!eglDestroySurface(g_display, reinterpret_cast<EGLSurface>(surface))) {
        setError("Failed to destroy window surface");
    }
}

} // extern "C"