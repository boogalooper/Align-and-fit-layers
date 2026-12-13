"""Estimate camera roll from the GeoCalib Pinhole up-vector field."""
import logging
from pathlib import Path
from threading import Lock

import cv2
import numpy as np


MODEL_NAME = 'geocalib-up.onnx'
MODEL_PATH = Path(__file__).resolve().parent / 'models' / MODEL_NAME
_session = None
_unavailable = False
_lock = Lock()


def make_session(path=MODEL_PATH, threads=2):
    import onnxruntime as ort

    opts = ort.SessionOptions()
    opts.intra_op_num_threads = threads
    opts.inter_op_num_threads = 1
    opts.add_session_config_entry('session.intra_op.allow_spinning', '0')
    return ort.InferenceSession(str(path), opts, providers=['CPUExecutionProvider'])


def model_input(rgb):
    height, width = rgb.shape[:2]
    # Keep the short side at 320 for typical images and cap extreme panoramas.
    scale = min(320/min(height,width), 768/max(height,width))
    w,h = max(32,round(width*scale/32)*32), max(32,round(height*scale/32)*32)
    image = cv2.resize(rgb,(w,h),interpolation=cv2.INTER_AREA if scale < 1 else cv2.INTER_LINEAR)
    return np.ascontiguousarray(image.transpose(2,0,1)[None], dtype=np.float32)/255


def estimate_scene(rgb, box, stopped=lambda: False, threads=2):
    global _session, _unavailable
    if _unavailable or stopped():
        return None
    try:
        image = model_input(rgb)
        with _lock:
            if _unavailable or stopped():
                return None
            if _session is None:
                try:
                    _session = make_session(threads=threads)
                except Exception:
                    _unavailable = True
                    logging.exception('GeoCalib недоступен. Поворот пропущен.')
                    return None
            session = _session
        # CPU InferenceSession.run is thread-safe; only initialization needs
        # the lock. Each call owns its input and returned arrays.
        if stopped():
            return None
        up, confidence = session.run(None, {'image': image})
        if stopped():
            return None
        h, w = rgb.shape[:2]
        l, t, r, b = box
        fh, fw = image.shape[2:]
        if up.shape != (1, 2, fh, fw) or confidence.shape != (1, fh, fw):
            logging.warning('Неподдерживаемые выходные данные GeoCalib')
            return None
        angle = fit_roll(up[0], confidence[0], (l/w, t/h, r/w, b/h), fw*h/(w*fh))
        return angle if angle is not None and np.isfinite(angle) else None
    except Exception:
        logging.exception('GeoCalib: ошибка оценки угла кадра. Поворот пропущен.')
        return None


def _solve(design, target, weights):
    root = np.sqrt(weights)
    params, _, rank, _ = np.linalg.lstsq(design*root[:,None],target*root,rcond=None)
    return params if rank == 2 else None


def fit_roll(up, confidence, subject, x_scale=1.0):
    """Fit the projected up directions outside the subject.

    In normalized image coordinates the pinhole up field is proportional to
    (a + k*x, -1 + k*y). Only a (horizontal component at the principal point)
    determines roll. Return a fit only if independent regions support it.
    """
    h,w = confidence.shape
    sample_y = np.linspace(.035,.965,48)
    sample_x = np.linspace(.035,.965,48)
    grid_x,grid_y = np.meshgrid(sample_x,sample_y)
    iy = np.rint(grid_y*(h-1)).astype(int)
    ix = np.rint(grid_x*(w-1)).astype(int)
    u,v = up[:,iy,ix]
    conf = confidence[iy,ix]
    l,t,r,b = subject
    keep = ((grid_x<l-.025) | (grid_x>r+.025) | (grid_y<t-.025) | (grid_y>b+.025))
    keep &= np.isfinite(u) & np.isfinite(v) & np.isfinite(conf) & (v<-.5) & (conf>=.02)
    if np.count_nonzero(keep)<48:
        return None
    gx,gy = grid_x[keep],grid_y[keep]
    x,y = (gx-.5)*w/min(w,h),(gy-.5)*h/min(w,h)
    u,v,conf = u[keep],v[keep],conf[keep]
    design = np.column_stack((v,v*x-u*y))
    target = -u
    weights = np.clip(conf,.005,1).astype(np.float64)
    robust = weights
    for _ in range(3):
        params = _solve(design,target,robust)
        if params is None:
            return None
        a,k = params
        model_u,model_v = a+k*x,-1+k*y
        error = np.degrees(np.arctan2(np.abs(model_u*v-model_v*u),model_u*u+model_v*v))
        robust = weights*np.minimum(1,2.0/np.maximum(error,.01))
    if np.average(np.minimum(error,12),weights=weights)>3.0:
        return None
    angle = float(np.degrees(np.arctan2(a/x_scale,1)))
    # An object or line near just one corner must not decide the horizon.
    groups = (gx>=.5).astype(int) + 2*(gy>=.5).astype(int)
    deviations = []
    for group in range(4):
        omit = (groups==group)
        if np.count_nonzero(omit)<12:
            continue
        alternate = _solve(design[~omit],target[~omit],robust[~omit])
        if alternate is None:
            continue
        deviations.append(abs(float(np.degrees(np.arctan2(alternate[0]/x_scale,1)))-angle))
    if len(deviations)<3 or max(deviations)>1.5:
        return None
    if abs(angle) < .75 or abs(angle) > 20:
        return None
    if abs(angle) > 8:
        # Demand a broad, consistent background for substantial corrections.
        if (len(deviations) != 4 or max(deviations) > .5 or len(conf) < 192
                or np.average(np.minimum(error,12),weights=weights) > 1.25):
            return None
    return angle


