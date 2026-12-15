"""Photo -> 3D head data (face.png + mesh.json) for Ollie's welcome screen and the talking head page.

Usage:  python make_head.py WORK OUT
  WORK holds crop.png (the face, cropped from the photo), face_landmarker.task and seg.task (MediaPipe models:
  face_landmarker/float16 and image_segmenter/selfie_multiclass_256x256 from storage.googleapis.com/mediapipe-models).
  OUT is normally ~/Library/Application Support/Ollie/avatar.
Needs: mediapipe, opencv-python-headless, numpy, scipy (Python 3.12).
Outputs: face.png (cleaned RGBA texture, background cut out), mesh.json (MediaPipe's 478-point face mesh with depth,
eye fills, and a relief grid for hair/neck/shoulders, plus landmark groups for the rig in head.js).
Step 1 paints out Ollie's orb cursor, which happened to be on the cheek in the first photo: adjust or drop it for others.
"""
import json, sys
import numpy as np, cv2
import mediapipe as mp
from mediapipe.tasks.python import vision, BaseOptions
from mediapipe.tasks.python.vision import FaceLandmarksConnections as C
from scipy.spatial import Delaunay
from scipy.ndimage import gaussian_filter, distance_transform_edt, label

HERE = sys.argv[1]; OUT = sys.argv[2]
img = cv2.cvtColor(cv2.imread(f"{HERE}/crop.png"), cv2.COLOR_BGR2RGB)
H, W = img.shape[:2]

# 1. Paint out Ollie's orb cursor + label that were on screen when the photo was taken.
hole = np.zeros((H, W), np.uint8)
cv2.circle(hole, (506, 341), 37, 255, -1)          # orb, its glow and santa hat
cv2.circle(hole, (490, 305), 9, 255, -1)           # sparkles above it
cv2.circle(hole, (502, 282), 7, 255, -1)
cv2.rectangle(hole, (526, 362), (606, 402), 255, -1)  # "Ollie" tag
rough = cv2.inpaint(img, hole, 5, cv2.INPAINT_TELEA)
clean = rough.copy()

def diffuse_fill(src, valid, region):
    """Fill region by multi-scale normalized blur of only the valid pixels (smooth, no smearing)."""
    out = src.astype(np.float32).copy(); w = valid.astype(np.float32)
    acc = np.zeros_like(out); wacc = np.zeros_like(w)
    for s in (3, 6, 12, 24, 48):
        num = cv2.GaussianBlur(out * w[..., None], (0, 0), s); den = cv2.GaussianBlur(w, (0, 0), s)
        m = (wacc < 0.5) & (den > 1e-3)
        acc[m] = num[m] / den[m, None]; wacc[m] = 1
    res = src.copy(); res[region] = np.clip(acc[region], 0, 255).astype(np.uint8)
    return res
# 2. Face landmarks (478 points, x/y in pixels, z in pixel-ish units, smaller z = closer).
mpimg = mp.Image(image_format=mp.ImageFormat.SRGB, data=np.ascontiguousarray(clean))
fl = vision.FaceLandmarker.create_from_options(vision.FaceLandmarkerOptions(
    base_options=BaseOptions(model_asset_path=f"{HERE}/face_landmarker.task"), num_faces=1,
    output_face_blendshapes=True))
res = fl.detect(mpimg)
lm = np.array([[p.x * W, p.y * H, -p.z * W] for p in res.face_landmarks[0]])  # z: + toward viewer

# Refill the cheek part of the hole from skin only (Telea smears hair into it), add a little grain.
oval_ring = np.array([[lm[c.start, 0], lm[c.start, 1]] for c in C.FACE_LANDMARKS_FACE_OVAL], np.float32)
inside = np.zeros((H, W), np.uint8); cv2.fillPoly(inside, [cv2.convexHull(oval_ring).astype(np.int32)], 1)
inside = cv2.erode(inside, np.ones((9, 9), np.uint8))
cheek = (hole > 0) & (inside > 0)
ring_src = (cv2.dilate(hole, np.ones((25, 25), np.uint8)) > 0) & (hole == 0) & (inside > 0)
clean = diffuse_fill(img, ring_src, cheek)
rng = np.random.default_rng(1)
grain = rng.normal(0, 2.2, (H, W, 1)); grain = cv2.GaussianBlur(grain, (0, 0), 0.7)[..., None]
clean = np.where(cheek[..., None], np.clip(clean + grain, 0, 255), np.where(hole[..., None] > 0, rough, img)).astype(np.uint8)
mpimg = mp.Image(image_format=mp.ImageFormat.SRGB, data=np.ascontiguousarray(clean))

# 3. Person mask: hair + skin + clothes, the connected blob containing the face.
seg = vision.ImageSegmenter.create_from_options(vision.ImageSegmenterOptions(
    base_options=BaseOptions(model_asset_path=f"{HERE}/seg.task"), output_confidence_masks=True))
conf = [m.numpy_view() for m in seg.segment(mpimg).confidence_masks]
person = 1.0 - conf[0]
blob, _ = label(person > 0.5)
keep = blob == blob[int(lm[1, 1]), int(lm[1, 0])]
# The person behind on the left touches us only through the clothes; drop what's left of our shirt line.
alpha = np.where(keep, person, 0).astype(np.float32)
alpha = cv2.GaussianBlur(alpha, (0, 0), 1.2)
cv2.imwrite(f"{OUT}/face.png", cv2.cvtColor(np.dstack([clean, (alpha * 255).astype(np.uint8)]), cv2.COLOR_RGBA2BGRA))

# 4. Face triangles straight from MediaPipe's own mesh (it has holes for eyes and mouth).
E = C.FACE_LANDMARKS_TESSELATION
face_tris = [[E[i].start, E[i + 1].start, E[i + 2].start] for i in range(0, len(E), 3)]
oval = [c.start for c in C.FACE_LANDMARKS_FACE_OVAL]

def ring(conns):  # ordered loop of a contour
    nxt = {c.start: c.end for c in conns}
    s = conns[0].start; out = [s]
    while nxt[out[-1]] != s: out.append(nxt[out[-1]])
    return out

# Fill the eye holes (eye contour + iris points) so the eyes show.
eye_tris = []
for eye, iris in ((C.FACE_LANDMARKS_LEFT_EYE, C.FACE_LANDMARKS_LEFT_IRIS),
                  (C.FACE_LANDMARKS_RIGHT_EYE, C.FACE_LANDMARKS_RIGHT_IRIS)):
    r = sorted({c.start for c in eye} | {c.end for c in eye})
    ir = sorted({c.start for c in iris} | {c.end for c in iris})
    pts = r + ir
    poly = lm[r][:, :2]
    hull = cv2.convexHull(poly.astype(np.float32))
    for t in Delaunay(lm[pts][:, :2]).simplices:
        cen = lm[[pts[i] for i in t]][:, :2].mean(0)
        if cv2.pointPolygonTest(hull, tuple(map(float, cen)), False) >= 0:
            eye_tris.append([pts[i] for i in t])

# 5. Head/hair/body around the face: a grid inside the person mask, with depth falling off from the face edge.
oval_poly = lm[oval][:, :2].astype(np.float32)
step = 14
extra = []
dil = cv2.dilate((alpha > 0.05).astype(np.uint8), np.ones((15, 15), np.uint8))
for y in range(0, H + 1, step):
    for x in range(0, W + 1, step):
        xi, yi = min(x, W - 1), min(y, H - 1)
        if not dil[yi, xi]: continue
        if cv2.pointPolygonTest(oval_poly, (float(x), float(y)), True) > -6: continue
        extra.append([x, y])
extra = np.array(extra, float)

# depth for extra points: nearest face-oval depth minus a falloff, hair domes back, body sits back.
oz = lm[oval]
chin_y = lm[152, 1]; cx = lm[oval][:, 0].mean()
def depth(p):
    d = np.hypot(*(oz[:, :2] - p).T)
    j = d.argmin(); base = oz[j, 2]
    dist = d[j]
    if p[1] > chin_y - 20:   # neck / shirt / hand: settle behind the chin
        return base - min(dist * 0.35, 45) - 15
    return base - min(dist * 0.6, 95)  # hair wraps back around the skull
ez = np.array([depth(p) for p in extra])
# smooth the extra depths a little with their neighbours
from scipy.spatial import cKDTree
kd = cKDTree(extra)
ez = np.array([ez[kd.query_ball_point(p, step * 1.6)].mean() for p in extra])

verts = np.vstack([lm, np.c_[extra, ez]])
n_face = len(lm)
# Stitch: Delaunay over oval ring + extra points, keep triangles outside the face oval and on the person.
ring_ids = ring(C.FACE_LANDMARKS_FACE_OVAL)
ids = ring_ids + list(range(n_face, len(verts)))
outer_tris = []
for t in Delaunay(verts[ids][:, :2]).simplices:
    tt = [ids[i] for i in t]
    P = verts[tt][:, :2]
    cen = P.mean(0)
    if cv2.pointPolygonTest(oval_poly, tuple(map(float, cen)), False) >= 0: continue
    if max(np.hypot(*(P[a] - P[b])) for a, b in ((0, 1), (1, 2), (0, 2))) > step * 3.2: continue
    if all(tt_i in ring_ids for tt_i in tt): continue
    a = np.mean([alpha[min(int(p[1]), H - 1), min(int(p[0]), W - 1)] for p in np.vstack([P, cen])])
    if a < 0.02: continue
    outer_tris.append(tt)

groups = {k: sorted({c.start for c in v} | {c.end for c in v}) for k, v in {
    "lips": C.FACE_LANDMARKS_LIPS, "leftEye": C.FACE_LANDMARKS_LEFT_EYE, "rightEye": C.FACE_LANDMARKS_RIGHT_EYE,
    "leftBrow": C.FACE_LANDMARKS_LEFT_EYEBROW, "rightBrow": C.FACE_LANDMARKS_RIGHT_EYEBROW,
    "leftIris": C.FACE_LANDMARKS_LEFT_IRIS, "rightIris": C.FACE_LANDMARKS_RIGHT_IRIS}.items()}
groups["oval"] = ring_ids
json.dump({
    "w": W, "h": H, "nFace": n_face,
    "verts": np.round(verts, 2).tolist(),
    "faceTris": face_tris, "eyeTris": eye_tris, "outerTris": outer_tris,
    "groups": groups,
    "blendshapes": {c.category_name: round(c.score, 3) for c in res.face_blendshapes[0]},
}, open(f"{OUT}/mesh.json", "w"))
print("verts", len(verts), "face", len(face_tris), "eye", len(eye_tris), "outer", len(outer_tris))
print("z range face", lm[:, 2].min().round(1), lm[:, 2].max().round(1), "nose", lm[1].round(1), "chin", lm[152].round(1))

# debug overlay
dbg = clean.copy()
for tri in face_tris + eye_tris + outer_tris:
    cv2.polylines(dbg, [verts[tri][:, :2].astype(np.int32)], True, (0, 255, 120), 1)
dbg = (dbg * 0.6 + clean * 0.4).astype(np.uint8)
dbg[alpha < 0.3] //= 3
cv2.imwrite(f"{HERE}/debug.png", cv2.cvtColor(dbg, cv2.COLOR_RGB2BGR))
