//! The upscale's pixel loops for Hayn's Kotlin (`UpscalePixels`, VID-54):
//! as Kotlin loops they took nine times as long on a Galaxy S25 Edge. Each call
//! answers whether the sizes fit; nothing is kept between calls.

use std::ffi::{c_void, CStr};
use std::slice;

use darkvid::upscale::{read_planes, read_tile, write_planes, write_tile, Frame, Tile};
use jni_sys::{jarray, jboolean, jclass, jint, jlong, jobject, jstring, JNIEnv, JNI_ABORT};

use crate::engine::upscale;
use crate::rows_ffi::Rows;

/// The bytes of a direct `ByteBuffer`.
///
/// # Safety
/// `buffer` is alive for the call and nothing else touches its bytes.
unsafe fn direct<'a>(env: *mut JNIEnv, buffer: jobject) -> Option<&'a mut [u8]> {
    let data = (**env).GetDirectBufferAddress?(env, buffer);
    let length = (**env).GetDirectBufferCapacity?(env, buffer);
    (!data.is_null() && length > 0)
        .then(|| slice::from_raw_parts_mut(data.cast::<u8>(), length as usize))
}

/// # Safety
/// `array` is an alive array.
unsafe fn length(env: *mut JNIEnv, array: jarray) -> Option<usize> {
    usize::try_from((**env).GetArrayLength?(env, array)).ok()
}

/// Runs `f` on a primitive array's elements in place. The collector may wait
/// while it runs, so `f` neither blocks nor calls back into Java, but to
/// hold another array: even `length` is asked before.
///
/// # Safety
/// `array` is an alive array of `length` elements, which are `T`.
unsafe fn elements<T, R>(
    env: *mut JNIEnv,
    array: jarray,
    length: usize,
    changed: bool,
    f: impl FnOnce(&mut [T]) -> R,
) -> Option<R> {
    let get = (**env).GetPrimitiveArrayCritical?;
    let release = (**env).ReleasePrimitiveArrayCritical?;
    let data = get(env, array, std::ptr::null_mut());
    if data.is_null() {
        return None;
    }
    let result = f(slice::from_raw_parts_mut(data.cast::<T>(), length));
    release(
        env,
        array,
        data.cast::<c_void>(),
        if changed { 0 } else { JNI_ABORT },
    );
    Some(result)
}

/// `[side, tileX, tileY, x, y, columns, rows]`, none of them negative.
unsafe fn tile(env: *mut JNIEnv, numbers: jarray) -> Option<Tile> {
    elements::<jint, _>(env, numbers, length(env, numbers)?, false, |n| {
        let at = |i: usize| usize::try_from(n[i]).ok();
        (n.len() == 7).then_some(())?;
        Some(Tile {
            side: at(0)?,
            tile_x: at(1)?,
            tile_y: at(2)?,
            x: at(3)?,
            y: at(4)?,
            columns: at(5)?,
            rows: at(6)?,
        })
    })?
}

fn frame(width: jint, height: jint) -> Option<Frame> {
    Some(Frame {
        width: usize::try_from(width).ok()?,
        height: usize::try_from(height).ok()?,
    })
}

/// Fills `values` with a frame's tile by `read`.
unsafe fn read(
    env: *mut JNIEnv,
    (rgba, width, height): (jobject, jint, jint),
    (numbers, values): (jarray, jarray),
    read: fn(&[u8], Frame, Tile, &mut [f32]) -> bool,
) -> jboolean {
    let done = || {
        let (rgba, frame, tile) = (
            direct(env, rgba)?,
            frame(width, height)?,
            tile(env, numbers)?,
        );
        elements::<f32, _>(env, values, length(env, values)?, true, |v| {
            read(rgba, frame, tile, v)
        })
    };
    done().unwrap_or(false).into()
}

/// Puts a tile's `values` in the enlarged frame by `write`.
unsafe fn write(
    env: *mut JNIEnv,
    (rgba, width, height): (jobject, jint, jint),
    (numbers, values): (jarray, jarray),
    write: fn(&[f32], Frame, Tile, &mut [u8]) -> bool,
) -> jboolean {
    let done = || {
        let (rgba, frame, tile) = (
            direct(env, rgba)?,
            frame(width, height)?,
            tile(env, numbers)?,
        );
        elements::<f32, _>(env, values, length(env, values)?, false, |v| {
            write(v, frame, tile, rgba)
        })
    };
    done().unwrap_or(false).into()
}

/// # Safety
/// Called by the JVM with the types `UpscalePixels` declares.
#[no_mangle]
pub unsafe extern "system" fn Java_app_naqaa_hayn_UpscalePixels_readTile(
    env: *mut JNIEnv,
    _: jclass,
    rgba: jobject,
    width: jint,
    height: jint,
    numbers: jarray,
    values: jarray,
) -> jboolean {
    read(env, (rgba, width, height), (numbers, values), read_tile)
}

/// # Safety
/// Called by the JVM with the types `UpscalePixels` declares.
#[no_mangle]
pub unsafe extern "system" fn Java_app_naqaa_hayn_UpscalePixels_writeTile(
    env: *mut JNIEnv,
    _: jclass,
    values: jarray,
    width: jint,
    height: jint,
    numbers: jarray,
    rgba: jobject,
) -> jboolean {
    write(env, (rgba, width, height), (numbers, values), write_tile)
}

/// # Safety
/// Called by the JVM with the types `UpscalePixels` declares.
#[no_mangle]
pub unsafe extern "system" fn Java_app_naqaa_hayn_UpscalePixels_readPlanes(
    env: *mut JNIEnv,
    _: jclass,
    rgba: jobject,
    width: jint,
    height: jint,
    numbers: jarray,
    values: jarray,
) -> jboolean {
    read(env, (rgba, width, height), (numbers, values), read_planes)
}

/// # Safety
/// Called by the JVM with the types `UpscalePixels` declares.
#[no_mangle]
pub unsafe extern "system" fn Java_app_naqaa_hayn_UpscalePixels_writePlanes(
    env: *mut JNIEnv,
    _: jclass,
    values: jarray,
    width: jint,
    height: jint,
    numbers: jarray,
    rgba: jobject,
) -> jboolean {
    write(env, (rgba, width, height), (numbers, values), write_planes)
}

/// # Safety
/// Called by the JVM with the types `UpscalePixels` declares.
#[no_mangle]
pub unsafe extern "system" fn Java_app_naqaa_hayn_UpscalePixels_toPlanes(
    env: *mut JNIEnv,
    _: jclass,
    rgb: jarray,
    planes: jarray,
) -> jboolean {
    let done = || {
        let (pixels, values) = (length(env, rgb)?, length(env, planes)?);
        elements::<u8, _>(env, rgb, pixels, false, |rgb| {
            elements::<f32, _>(env, planes, values, true, |planes| {
                upscale::to_planes(rgb, planes)
            })
        })?
    };
    done().unwrap_or(false).into()
}

/// # Safety
/// Called by the JVM with the types `UpscalePixels` declares.
#[no_mangle]
pub unsafe extern "system" fn Java_app_naqaa_hayn_UpscalePixels_fromPlanes(
    env: *mut JNIEnv,
    _: jclass,
    planes: jarray,
    rgb: jarray,
) -> jboolean {
    let done = || {
        let (values, pixels) = (length(env, planes)?, length(env, rgb)?);
        elements::<f32, _>(env, planes, values, false, |planes| {
            elements::<u8, _>(env, rgb, pixels, true, |rgb| {
                upscale::from_planes(planes, rgb)
            })
        })?
    };
    done().unwrap_or(false).into()
}

/// 0 when the file does not open as a PNG read row by row.
///
/// # Safety
/// Called by the JVM with the types `PngRows` declares.
#[no_mangle]
pub unsafe extern "system" fn Java_app_naqaa_hayn_PngRows_openRows(
    env: *mut JNIEnv,
    _: jclass,
    path: jstring,
) -> jlong {
    let open = || {
        let chars = (**env).GetStringUTFChars?(env, path, std::ptr::null_mut());
        if chars.is_null() {
            return None;
        }
        let rows = CStr::from_ptr(chars).to_str().ok().and_then(Rows::open);
        (**env).ReleaseStringUTFChars?(env, path, chars);
        rows
    };
    open().map_or(0, |rows| Box::into_raw(Box::new(rows)) as jlong)
}

/// The width in the high half, the height in the low one.
///
/// # Safety
/// `rows` is from `openRows` and not closed.
#[no_mangle]
pub unsafe extern "system" fn Java_app_naqaa_hayn_PngRows_sizeOf(
    _: *mut JNIEnv,
    _: jclass,
    rows: jlong,
) -> jlong {
    let (width, height) = (*(rows as *const Rows)).size();
    jlong::from(width) << 32 | jlong::from(height)
}

/// Fills a direct buffer with the next RGBA rows.
///
/// # Safety
/// `rows` is from `openRows` and not closed; one call at a time.
#[no_mangle]
pub unsafe extern "system" fn Java_app_naqaa_hayn_PngRows_readRows(
    env: *mut JNIEnv,
    _: jclass,
    rows: jlong,
    rgba: jobject,
) -> jboolean {
    direct(env, rgba)
        .is_some_and(|rgba| (*(rows as *mut Rows)).read(rgba))
        .into()
}

/// # Safety
/// `rows` is from `openRows`, closed once.
#[no_mangle]
pub unsafe extern "system" fn Java_app_naqaa_hayn_PngRows_closeRows(
    _: *mut JNIEnv,
    _: jclass,
    rows: jlong,
) {
    drop(Box::from_raw(rows as *mut Rows));
}
