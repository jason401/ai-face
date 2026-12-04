"""A glTF binary (.vrm) held as its JSON and one bytearray per bufferView, so accessors can be
rewritten in place and images replaced by ones of another size before it is packed again."""
import json
import struct

import numpy as np

COMPONENTS = {'SCALAR': 1, 'VEC2': 2, 'VEC3': 3, 'VEC4': 4, 'MAT4': 16}


class GLB:
    def __init__(self, path):
        b = open(path, 'rb').read()
        assert b[:4] == b'glTF', f'{path}: not a glTF binary'
        n = struct.unpack('<I', b[12:16])[0]
        self.j = json.loads(b[20:20 + n])
        o = 20 + n
        size = struct.unpack('<I', b[o:o + 4])[0]
        assert b[o + 4:o + 8] == b'BIN\0'
        data = b[o + 8:o + 8 + size]
        self.views = [bytearray(data[v.get('byteOffset', 0):v.get('byteOffset', 0) + v['byteLength']])
                      for v in self.j['bufferViews']]

    # Float accessors (positions, normals, matrices): read and written as (count, k) arrays.
    def read(self, i):
        a = self.j['accessors'][i]
        assert 'sparse' not in a and a['componentType'] == 5126, 'dense float accessors only'
        v = self.j['bufferViews'][a['bufferView']]
        k = COMPONENTS[a['type']]
        assert v.get('byteStride', 4 * k) == 4 * k, 'no interleaved buffers'
        o = a.get('byteOffset', 0)
        raw = self.views[a['bufferView']][o:o + 4 * k * a['count']]
        return np.frombuffer(bytes(raw), np.float32).reshape(-1, k).astype(float)

    def write(self, i, x):
        a = self.j['accessors'][i]
        o = a.get('byteOffset', 0)
        data = np.ascontiguousarray(x, np.float32)
        self.views[a['bufferView']][o:o + data.nbytes] = data.tobytes()
        if a['type'] == 'VEC3' and 'min' in a:
            a['min'], a['max'] = data.min(0).tolist(), data.max(0).tolist()

    # Morph targets are sparse accessors without a base view: indices and values only.
    def read_sparse(self, i):
        a = self.j['accessors'][i]
        sp = a['sparse']
        assert 'bufferView' not in a
        it = {5121: np.uint8, 5123: np.uint16, 5125: np.uint32}[sp['indices']['componentType']]
        ri, rv = sp['indices'], sp['values']
        oi, ov = ri.get('byteOffset', 0), rv.get('byteOffset', 0)
        idx = np.frombuffer(bytes(self.views[ri['bufferView']][oi:oi + np.dtype(it).itemsize * sp['count']]), it).astype(int)
        d = np.frombuffer(bytes(self.views[rv['bufferView']][ov:ov + 12 * sp['count']]), np.float32).reshape(-1, 3).astype(float)
        return idx, d

    def write_sparse(self, i, d):
        a = self.j['accessors'][i]
        rv = a['sparse']['values']
        o = rv.get('byteOffset', 0)
        data = np.ascontiguousarray(d, np.float32)
        self.views[rv['bufferView']][o:o + data.nbytes] = data.tobytes()
        if 'min' in a:
            a['min'], a['max'] = data.min(0).tolist(), data.max(0).tolist()

    def image(self, i):
        return bytes(self.views[self.j['images'][i]['bufferView']])

    def set_image(self, i, png):
        im = self.j['images'][i]
        self.views[im['bufferView']] = bytearray(png)
        im['mimeType'] = 'image/png'

    def save(self, path):
        body = bytearray()
        for v, data in zip(self.j['bufferViews'], self.views):
            body += b'\0' * (-len(body) % 4)
            v['byteOffset'] = len(body)
            v['byteLength'] = len(data)
            body += data
        body += b'\0' * (-len(body) % 4)
        self.j['buffers'] = [{'byteLength': len(body)}]
        js = json.dumps(self.j, separators=(',', ':')).encode()
        js += b' ' * (-len(js) % 4)
        out = b'glTF' + struct.pack('<II', 2, 12 + 8 + len(js) + 8 + len(body))
        out += struct.pack('<I', len(js)) + b'JSON' + js + struct.pack('<I', len(body)) + b'BIN\0' + bytes(body)
        open(path, 'wb').write(out)


def read_indices(g, i):
    a = g.j['accessors'][i]
    it = {5121: np.uint8, 5123: np.uint16, 5125: np.uint32}[a['componentType']]
    o = a.get('byteOffset', 0)
    raw = g.views[a['bufferView']][o:o + np.dtype(it).itemsize * a['count']]
    return np.frombuffer(bytes(raw), it).astype(int)
