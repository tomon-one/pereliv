//! Android: cpal спрашивает систему через Java, ему нужны Java-машина и контекст приложения.
//! Через dart:ffi их никто не передаёт, поэтому `MainActivity` грузит библиотеку, а `JNI_OnLoad` берёт контекст сам.

use std::ffi::c_void;
use std::ptr::null_mut;

use jni_sys::{JNI_ERR, JNI_OK, JNI_VERSION_1_6, JNIEnv, JavaVM, jint};

unsafe fn application(env: *mut JNIEnv) -> Option<*mut c_void> {
    unsafe {
        let f = **env;
        let class = f.FindClass?(env, c"android/app/ActivityThread".as_ptr());
        if class.is_null() || f.ExceptionCheck?(env) != 0 {
            f.ExceptionClear?(env);
            return None;
        }
        let method = f.GetStaticMethodID?(
            env,
            class,
            c"currentApplication".as_ptr(),
            c"()Landroid/app/Application;".as_ptr(),
        );
        if method.is_null() || f.ExceptionCheck?(env) != 0 {
            f.ExceptionClear?(env);
            return None;
        }
        let app = f.CallStaticObjectMethodA?(env, class, method, null_mut());
        if app.is_null() || f.ExceptionCheck?(env) != 0 {
            f.ExceptionClear?(env);
            return None;
        }
        // Глобальная ссылка: контекст живёт, пока живёт процесс
        let global = f.NewGlobalRef?(env, app);
        f.DeleteLocalRef?(env, app);
        f.DeleteLocalRef?(env, class);
        (!global.is_null()).then_some(global.cast())
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn JNI_OnLoad(vm: *mut JavaVM, _reserved: *mut c_void) -> jint {
    unsafe {
        let mut env: *mut JNIEnv = null_mut();
        let Some(get_env) = (**vm).GetEnv else { return JNI_ERR };
        if get_env(vm, (&mut env as *mut *mut JNIEnv).cast(), JNI_VERSION_1_6) != JNI_OK || env.is_null() {
            return JNI_ERR;
        }
        match application(env) {
            Some(context) => ndk_context::initialize_android_context(vm.cast(), context),
            // Без контекста движок загрузится, а звук скажет понятную причину
            None => return JNI_VERSION_1_6,
        }
        JNI_VERSION_1_6
    }
}
