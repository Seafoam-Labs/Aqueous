#!/usr/bin/env python3
"""Read-only discovery of DRM plane color pipelines and writeback connectors.

Reports, per DRM node: driver, plane COLOR_PIPELINE roots with their colorop
chains (type, bypass, named curves, multiplier range, LUT size), and any
writeback connectors (hidden unless DRM_CLIENT_CAP_WRITEBACK_CONNECTORS is
set). Never sets master, never writes a property, never modesets: safe to run
against the GPUs of a live session. Usage:

    python3 probe-color-pipelines.py [/dev/dri/cardN ...]
"""
import ctypes
import ctypes.util
import fcntl
import os
import sys

DRM_CLIENT_CAP_ATOMIC = 3
DRM_CLIENT_CAP_UNIVERSAL_PLANES = 2
DRM_CLIENT_CAP_WRITEBACK_CONNECTORS = 5
DRM_CLIENT_CAP_PLANE_COLOR_PIPELINE = 7
DRM_MODE_OBJECT_PLANE = 0xAAAAAAAA
DRM_MODE_OBJECT_COLOROP = 0xFAFAFAFA
DRM_MODE_CONNECTOR_WRITEBACK = 18
DRM_MODE_PROP_RANGE = 1 << 0
DRM_MODE_PROP_ENUM = 1 << 2
DRM_MODE_PROP_BLOB = 1 << 3
DRM_MODE_PROP_SIGNED_RANGE = 1 << 6
COLOROP_TYPES = {0: "1D Curve", 1: "1D LUT", 2: "3x4 Matrix", 3: "Multiplier", 4: "3D LUT"}
PLANE_TYPES = {0: "overlay", 1: "primary", 2: "cursor"}


class PropEnum(ctypes.Structure):
    _fields_ = [("value", ctypes.c_uint64), ("name", ctypes.c_char * 32)]


class PropertyRes(ctypes.Structure):
    _fields_ = [("prop_id", ctypes.c_uint32), ("flags", ctypes.c_uint32),
                ("name", ctypes.c_char * 32),
                ("count_values", ctypes.c_int), ("values", ctypes.POINTER(ctypes.c_uint64)),
                ("count_enums", ctypes.c_int), ("enums", ctypes.POINTER(PropEnum)),
                ("count_blobs", ctypes.c_int), ("blob_ids", ctypes.POINTER(ctypes.c_uint32))]


class ObjectProperties(ctypes.Structure):
    _fields_ = [("count_props", ctypes.c_uint32),
                ("props", ctypes.POINTER(ctypes.c_uint32)),
                ("prop_values", ctypes.POINTER(ctypes.c_uint64))]


class PlaneRes(ctypes.Structure):
    _fields_ = [("count_planes", ctypes.c_uint32),
                ("planes", ctypes.POINTER(ctypes.c_uint32))]


class Resources(ctypes.Structure):
    _fields_ = [("count_fbs", ctypes.c_uint32), ("fbs", ctypes.POINTER(ctypes.c_uint32)),
                ("count_crtcs", ctypes.c_uint32), ("crtcs", ctypes.POINTER(ctypes.c_uint32)),
                ("count_connectors", ctypes.c_uint32),
                ("connectors", ctypes.POINTER(ctypes.c_uint32)),
                ("count_encoders", ctypes.c_uint32),
                ("encoders", ctypes.POINTER(ctypes.c_uint32)),
                ("min_width", ctypes.c_uint32), ("max_width", ctypes.c_uint32),
                ("min_height", ctypes.c_uint32), ("max_height", ctypes.c_uint32)]


class ConnectorHead(ctypes.Structure):
    _fields_ = [("connector_id", ctypes.c_uint32), ("encoder_id", ctypes.c_uint32),
                ("connector_type", ctypes.c_uint32), ("connector_type_id", ctypes.c_uint32)]


class Version(ctypes.Structure):
    _fields_ = [("version_major", ctypes.c_int), ("version_minor", ctypes.c_int),
                ("version_patchlevel", ctypes.c_int), ("name_len", ctypes.c_int),
                ("name", ctypes.c_char_p), ("date_len", ctypes.c_int),
                ("date", ctypes.c_char_p), ("desc_len", ctypes.c_int),
                ("desc", ctypes.c_char_p)]


drm = ctypes.CDLL(ctypes.util.find_library("drm"), use_errno=True)
drm.drmGetVersion.argtypes = [ctypes.c_int]
drm.drmGetVersion.restype = ctypes.POINTER(Version)
drm.drmFreeVersion.argtypes = [ctypes.POINTER(Version)]
drm.drmSetClientCap.argtypes = [ctypes.c_int, ctypes.c_uint64, ctypes.c_uint64]
drm.drmSetClientCap.restype = ctypes.c_int
drm.drmModeGetPlaneResources.argtypes = [ctypes.c_int]
drm.drmModeGetPlaneResources.restype = ctypes.POINTER(PlaneRes)
drm.drmModeFreePlaneResources.argtypes = [ctypes.POINTER(PlaneRes)]
drm.drmModeObjectGetProperties.argtypes = [ctypes.c_int, ctypes.c_uint32, ctypes.c_uint32]
drm.drmModeObjectGetProperties.restype = ctypes.POINTER(ObjectProperties)
drm.drmModeFreeObjectProperties.argtypes = [ctypes.POINTER(ObjectProperties)]
drm.drmModeGetProperty.argtypes = [ctypes.c_int, ctypes.c_uint32]
drm.drmModeGetProperty.restype = ctypes.POINTER(PropertyRes)
drm.drmModeFreeProperty.argtypes = [ctypes.POINTER(PropertyRes)]
drm.drmModeGetResources.argtypes = [ctypes.c_int]
drm.drmModeGetResources.restype = ctypes.POINTER(Resources)
drm.drmModeFreeResources.argtypes = [ctypes.POINTER(Resources)]
drm.drmModeGetConnector.argtypes = [ctypes.c_int, ctypes.c_uint32]
drm.drmModeGetConnector.restype = ctypes.POINTER(ConnectorHead)
drm.drmModeFreeConnector.argtypes = [ctypes.POINTER(ConnectorHead)]


def s3132(raw):
    magnitude = (raw & ((1 << 63) - 1)) / float(1 << 32)
    return -magnitude if raw >> 63 else magnitude


def object_props(fd, obj, kind):
    """Yield (name, property pointer, value) for a DRM object; caller frees."""
    props = drm.drmModeObjectGetProperties(fd, obj, kind)
    if not props:
        return
    try:
        for i in range(props.contents.count_props):
            p = drm.drmModeGetProperty(fd, props.contents.props[i])
            if not p:
                continue
            yield p.contents.name.decode(), p, props.contents.prop_values[i]
    finally:
        drm.drmModeFreeObjectProperties(props)


def describe_node(fd, node_id):
    parts = []
    curves = []
    for name, p, value in object_props(fd, node_id, DRM_MODE_OBJECT_COLOROP):
        try:
            flags = p.contents.flags
            if name == "TYPE":
                parts.append(COLOROP_TYPES.get(value, f"type={value}"))
            elif name == "BYPASS":
                parts.append("bypassable")
            elif name == "CURVE_1D_TYPE":
                curves = [p.contents.enums[i].name.decode()
                          for i in range(p.contents.count_enums)]
            elif name == "MULTIPLIER" and flags & (DRM_MODE_PROP_RANGE | DRM_MODE_PROP_SIGNED_RANGE):
                lo, hi = p.contents.values[0], p.contents.values[1]
                parts.append(f"range=[{s3132(lo):g}, {s3132(hi):g}]")
            elif name == "SIZE":
                parts.append(f"size={value}")
            elif "INTERPOLATION" in name and flags & DRM_MODE_PROP_ENUM:
                parts.append("interp=" + ",".join(
                    p.contents.enums[i].name.decode() for i in range(p.contents.count_enums)))
        finally:
            drm.drmModeFreeProperty(p)
    if curves:
        parts.append("curves={" + ", ".join(curves) + "}")
    return " ".join(parts)


def probe(path):
    fd = os.open(path, os.O_RDWR | os.O_CLOEXEC)
    try:
        version = drm.drmGetVersion(fd)
        driver = version.contents.name.decode() if version else "?"
        if version:
            drm.drmFreeVersion(version)
        print(f"== {path}: {driver}")
        for cap, label in ((DRM_CLIENT_CAP_ATOMIC, "atomic"),
                           (DRM_CLIENT_CAP_UNIVERSAL_PLANES, "universal-planes"),
                           (DRM_CLIENT_CAP_WRITEBACK_CONNECTORS, "writeback"),
                           (DRM_CLIENT_CAP_PLANE_COLOR_PIPELINE, "plane-color-pipeline")):
            ret = drm.drmSetClientCap(fd, cap, 1)
            print(f"  cap {label}: {'ok' if ret == 0 else f'unavailable ({ret})'}")
        planes = drm.drmModeGetPlaneResources(fd)
        if planes:
            for i in range(planes.contents.count_planes):
                plane_id = planes.contents.planes[i]
                plane_type, roots = "?", None
                for name, p, value in object_props(fd, plane_id, DRM_MODE_OBJECT_PLANE):
                    if name == "type":
                        plane_type = PLANE_TYPES.get(value, str(value))
                    elif name == "COLOR_PIPELINE" and p.contents.flags & DRM_MODE_PROP_ENUM:
                        roots = [(p.contents.enums[j].value,
                                  p.contents.enums[j].name.decode())
                                 for j in range(p.contents.count_enums)]
                    drm.drmModeFreeProperty(p)
                if roots is None:
                    print(f"  plane {plane_id} ({plane_type}): no COLOR_PIPELINE")
                    continue
                print(f"  plane {plane_id} ({plane_type}):")
                for root, root_name in roots:
                    if root == 0:
                        continue
                    chain = []
                    node, seen = root, set()
                    while node and node not in seen:
                        seen.add(node)
                        chain.append(f"[{node}] {describe_node(fd, node)}")
                        nxt = 0
                        for name, p, value in object_props(fd, node, DRM_MODE_OBJECT_COLOROP):
                            if name == "NEXT":
                                nxt = value
                            drm.drmModeFreeProperty(p)
                        node = nxt
                    print(f"    root {root} ({root_name}): " + " -> ".join(chain))
            drm.drmModeFreePlaneResources(planes)
        res = drm.drmModeGetResources(fd)
        if res:
            writeback = []
            for i in range(res.contents.count_connectors):
                conn = drm.drmModeGetConnector(fd, res.contents.connectors[i])
                if conn:
                    if conn.contents.connector_type == DRM_MODE_CONNECTOR_WRITEBACK:
                        writeback.append(conn.contents.connector_id)
                    drm.drmModeFreeConnector(conn)
            print(f"  writeback connectors: {writeback if writeback else 'none'}")
            drm.drmModeFreeResources(res)
    finally:
        os.close(fd)


def main():
    paths = sys.argv[1:]
    if not paths:
        paths = sorted(f"/dev/dri/{n}" for n in os.listdir("/dev/dri")
                       if n.startswith("card") and n[4:].isdigit())
    for path in paths:
        try:
            probe(path)
        except OSError as e:
            print(f"== {path}: cannot open ({e})")


if __name__ == "__main__":
    main()