"""Development helper: extract only high-frequency paper grain from the supplied reference.

Requires Pillow, numpy and opencv-python. Not used at app runtime.
The source reference is the one supplied by the user in this conversation.
"""
from pathlib import Path
import cv2
import numpy as np
from PIL import Image

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / 'design_reference' / '用户指定_相纸纹理原图.png'
OUTPUT = ROOT / 'assets' / 'paper' / 'instax_texture_only.png'

# Crop the print, excluding the white photography background.
gray = np.asarray(Image.open(SOURCE).convert('RGB').crop((220, 54, 782, 946)).convert('L'), dtype=np.uint8)
h, w = gray.shape

# The photographed inner-window edges differ slightly from the millimetre layout
# in the app. Align the texture field to the app's photo-window coordinates first,
# so the exclusion mask doesn't leave an unintended blank halo around the photo.
src_x1, src_x2 = 42.0, 521.0
src_y1, src_y2 = 76.0, 723.0
dst_x1, dst_x2 = 4.67 / 54.0 * w, (4.67 + 45.05) / 54.0 * w
dst_y1, dst_y2 = 7.95 / 86.0 * h, (7.95 + 61.29) / 86.0 * h

def inverse_piecewise(dst, d1, d2, s1, s2, limit):
    if dst < d1:
        return dst * s1 / d1
    if dst <= d2:
        return s1 + (dst - d1) * (s2 - s1) / (d2 - d1)
    return s2 + (dst - d2) * (limit - s2) / (limit - d2)

map_x = np.empty((h, w), np.float32)
map_y = np.empty((h, w), np.float32)
xs = np.array([inverse_piecewise(x, dst_x1, dst_x2, src_x1, src_x2, w-1) for x in range(w)], np.float32)
ys = np.array([inverse_piecewise(y, dst_y1, dst_y2, src_y1, src_y2, h-1) for y in range(h)], np.float32)
map_x[:] = xs[None, :]
map_y[:] = ys[:, None]
aligned = cv2.remap(gray, map_x, map_y, cv2.INTER_CUBIC, borderMode=cv2.BORDER_REFLECT_101)

# Mask photographed geometry only; keep the texture reaching the physical paper edges.
invalid = np.zeros((h, w), np.uint8)
invalid[:3, :] = invalid[-3:, :] = 255
invalid[:, :3] = invalid[:, -3:] = 255
cv2.rectangle(
    invalid,
    (max(0, int(dst_x1)-2), max(0, int(dst_y1)-2)),
    (min(w-1, int(dst_x2)+2), min(h-1, int(dst_y2)+2)),
    255, thickness=-1,
)
# The seam and retaining tabs are geometry, not texture. The split itself is 74.2 mm.
split_src = round(74.2 / 86.0 * h)
invalid[max(0, split_src-6):min(h, split_src+7), :] = 255
invalid[h-4:h, :] = 255

clean = cv2.inpaint(aligned, invalid, 7, cv2.INPAINT_TELEA)
residual = clean.astype(np.float32) - cv2.GaussianBlur(clean, (0, 0), 2.6).astype(np.float32)
# Low-opacity surface-only grain, excluding broad lighting and bevel shadows.
dark = np.clip((0.25 - residual) * 1.35, 0, 10.0)
light = np.clip((residual - 0.45) * 0.92, 0, 4.0)
dark[invalid > 0] = 0
light[invalid > 0] = 0
# The bottom note area is subtly finer/lighter in the supplied reference.
dark[split_src:, :] *= .78
light[split_src:, :] *= .82

W, H = 1276, 2032
D = cv2.resize(dark, (W, H), interpolation=cv2.INTER_CUBIC)
L = cv2.resize(light, (W, H), interpolation=cv2.INTER_CUBIC)
px = lambda mm, total, n: int(round(mm / total * n))
pl, pt = px(4.67, 54, W), px(7.95, 86, H)
pr, pb = px(4.67 + 45.05, 54, W), px(7.95 + 61.29, 86, H)
# Exact transparent window and a 5 px resampling safety rim.
D[max(0, pt-5):min(H, pb+5), max(0, pl-5):min(W, pr+5)] = 0
L[max(0, pt-5):min(H, pb+5), max(0, pl-5):min(W, pr+5)] = 0

rgba = np.zeros((H, W, 4), np.uint8)
rgba[:, :, :3] = (146, 142, 137)
rgba[:, :, 3] = np.clip(np.rint(D), 0, 10).astype(np.uint8)
light_alpha = np.clip(np.rint(L), 0, 4).astype(np.uint8)
use = (light_alpha > 0) & (rgba[:, :, 3] == 0)
rgba[use, 0:3] = (255, 254, 250)
rgba[use, 3] = light_alpha[use]
rgba[max(0, pt-5):min(H, pb+5), max(0, pl-5):min(W, pr+5), 3] = 0

OUTPUT.parent.mkdir(parents=True, exist_ok=True)
Image.fromarray(rgba, 'RGBA').save(OUTPUT, optimize=True)
print(f'Wrote {OUTPUT} ({W}x{H}); max alpha={rgba[:,:,3].max()}')
