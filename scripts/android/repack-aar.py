#!/usr/bin/env python3
"""Rebuilds the classes.jar of the AAR that build_aar.py wrote.

build_aar.py's classes.jar (the dist_jar sdk/android:libwebrtc, direct deps only) cannot be
used as it is outside Chromium:

  - Chromium's compile_java.py compiles with `--release 25`, so a javac older than 25 cannot
    read the classes.
  - It lacks jni_zero's generated Java: the <Class>Jni classes (they are in each
    generate_jni() target's own *_java library, which is not a direct dep) and J.N plus
    org.jni_zero.GEN_JNI (the final JNI srcjar of the native library, which an APK target
    compiles in). Without them the first call into WebRTC throws NoClassDefFoundError.

This script runs after build_aar.py, with WebRTC's own JDK, and changes no source:

  1. <Class>Jni: each one the jar needs (one per Natives interface) is compiled from its
     generate_jni() srcjar together with that srcjar's placeholder GEN_JNI; only the *Jni
     classes are kept, as generate_jni()'s *_java target does.
  2. Every class of build_aar.py's classes.jar is compiled again from its source file (found
     by the class's package and SourceFile attribute) with `javac --release <N>`.
  3. The final JNI srcjar of libjingle_peerconnection_so (J/N.java, org/jni_zero/GEN_JNI.java)
     is compiled.
  4. Checks (any failure stops the build):
     - the class set is build_aar.py's plus only the JNI glue;
     - each class keeps its access flags, super class, interfaces, source file and every
       non-synthetic field and method (synthetic members such as lambda bodies may be named
       differently by javac for another release);
     - every class file's major version is at most the release's (61 for Java 17);
     - every Natives interface has its <Class>Jni class, which implements it;
     - every native method of J.N is exported as Java_J_N_<name> by the .so of every ABI;
     - each GEN_JNI method forwards to the J.N method named by jni_zero's hash;
     - every GEN_JNI method a <Class>Jni calls exists; a missing one is allowed only if its
       native code is in none of the libraries (no ABI exports its hashed name), and is listed
       in the report (calling it throws).
  5. A new AAR is written: the same entries in the same order, AndroidManifest.xml and the
     .so files byte for byte, the new classes.jar; fixed timestamps.

The report ends with "RESULT: PASS" or "RESULT: FAIL".
"""

import argparse
import base64
import collections
import hashlib
import io
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import zipfile

ZIP_TIME = (2001, 1, 1, 0, 0, 0)  # the time Chromium's hermetic zips use
ACC_NATIVE = 0x0100
ACC_SYNTHETIC = 0x1000
INVOKESTATIC = 0xb8
GEN_JNI = 'org/jni_zero/GEN_JNI'
J_N = 'J/N'
JAVA_PREFIX = 'Java_J_N_'


class Fail(Exception):
  pass


# --- class files ----------------------------------------------------------------------------


def parse_class(data):
  """The parts of a class file the checks need."""
  if data[:4] != b'\xca\xfe\xba\xbe':
    raise Fail('not a class file')
  u16 = lambda at: struct.unpack('>H', data[at:at + 2])[0]
  u32 = lambda at: struct.unpack('>I', data[at:at + 4])[0]
  count, i, k = u16(8), 10, 1
  pool = {}
  while k < count:
    tag = data[i]
    if tag == 1:
      n = u16(i + 1)
      pool[k] = (1, data[i + 3:i + 3 + n].decode('utf-8', 'surrogatepass'))
      i += 3 + n
    elif tag in (7, 8, 16, 19, 20):
      pool[k] = (tag, u16(i + 1))
      i += 3
    elif tag in (9, 10, 11, 12):
      pool[k] = (tag, u16(i + 1), u16(i + 3))
      i += 5
    elif tag in (3, 4, 17, 18):
      i += 5
    elif tag in (5, 6):
      i += 9
      k += 1
    elif tag == 15:
      i += 4
    else:
      raise Fail('unknown constant pool tag %d' % tag)
    k += 1
  utf = lambda idx: pool[idx][1]
  cname = lambda idx: utf(pool[idx][1]) if idx else None

  def method_ref(idx):
    e = pool.get(idx)
    if not e or e[0] not in (10, 11):
      return None
    nat = pool[e[2]]
    return (cname(e[1]), utf(nat[1]), utf(nat[2]))

  access, this, sup = struct.unpack('>HHH', data[i:i + 6])
  i += 6
  interfaces = [cname(u16(i + 2 + 2 * j)) for j in range(u16(i))]
  i += 2 + 2 * len(interfaces)
  members = {}
  calls = {}  # (name, desc) -> set of (owner, name, desc) called with invokestatic
  for key in ('fields', 'methods'):
    lst = []
    n = u16(i)
    i += 2
    for _ in range(n):
      m = (u16(i), utf(u16(i + 2)), utf(u16(i + 4)))
      i += 6
      attrs = u16(i)
      i += 2
      for _ in range(attrs):
        if key == 'methods' and utf(u16(i)) == 'Code':
          code = data[i + 14:i + 14 + u32(i + 10)]
          targets = set()
          for p in range(len(code) - 2):
            if code[p] == INVOKESTATIC:
              r = method_ref(struct.unpack('>H', code[p + 1:p + 3])[0])
              if r:
                targets.add(r)
          calls[m[1:]] = targets
        i += 6 + u32(i + 2)
      lst.append(m)
    members[key] = lst
  source = None
  attrs = u16(i)
  i += 2
  for _ in range(attrs):
    if utf(u16(i)) == 'SourceFile':
      source = utf(u16(i + 6))
    i += 6 + u32(i + 2)
  refs = {method_ref(idx) for idx in pool} - {None}
  classes = {utf(e[1]) for e in pool.values() if e[0] == 7}
  return {
      'major': u16(6),
      'access': access,
      'this': cname(this),
      'super': cname(sup),
      'interfaces': interfaces,
      'fields': members['fields'],
      'methods': members['methods'],
      'source': source,
      'refs': refs,  # every method reference in the constant pool
      'classes': classes,  # every class constant
      'calls': calls,
  }


def api(info):
  return {
      'access': info['access'],
      'super': info['super'],
      'interfaces': info['interfaces'],
      'source': info['source'],
      'fields': sorted(m for m in info['fields'] if not m[0] & ACC_SYNTHETIC),
      'methods': sorted(m for m in info['methods'] if not m[0] & ACC_SYNTHETIC),
  }


def referenced_classes(data):
  """Class names a class file refers to: its class constants and the class names in its
  descriptors and signatures (annotations are referenced only there)."""
  names = set()
  for m in re.finditer(rb'L([A-Za-z_$][\w$]*(?:/[\w$]+)+);', data):
    names.add(m.group(1).decode('ascii'))
  names.update(c for c in parse_class(data)['classes'] if not c.startswith('['))
  return names


# --- ELF dynamic symbols --------------------------------------------------------------------


def exported_symbols(data):
  """The defined, global or weak, default-visibility dynamic symbols of an ELF file."""
  if data[:4] != b'\x7fELF':
    raise Fail('not an ELF file')
  is64, end = data[4] == 2, ('<' if data[5] == 1 else '>')
  if is64:
    shoff = struct.unpack(end + 'Q', data[0x28:0x30])[0]
    shentsize, shnum = struct.unpack(end + 'HH', data[0x3a:0x3e])
  else:
    shoff = struct.unpack(end + 'I', data[0x20:0x24])[0]
    shentsize, shnum = struct.unpack(end + 'HH', data[0x2e:0x32])
  sections = []
  for n in range(shnum):
    at = shoff + n * shentsize
    if is64:
      f = struct.unpack(end + 'IIQQQQIIQQ', data[at:at + 64])
    else:
      f = struct.unpack(end + 'IIIIIIIIII', data[at:at + 40])
    sections.append({'type': f[1], 'offset': f[4], 'size': f[5], 'link': f[6], 'entsize': f[9]})
  names = set()
  for s in sections:
    if s['type'] != 11:  # SHT_DYNSYM
      continue
    strtab = sections[s['link']]['offset']
    for at in range(s['offset'] + s['entsize'], s['offset'] + s['size'], s['entsize']):
      if is64:
        st_name, st_info, st_other, st_shndx = struct.unpack(end + 'IBBH', data[at:at + 8])
      else:
        st_name = struct.unpack(end + 'I', data[at:at + 4])[0]
        st_info, st_other, st_shndx = struct.unpack(end + 'BBH', data[at + 12:at + 16])
      if st_shndx == 0 or st_info >> 4 not in (1, 2) or st_other & 3 != 0:
        continue
      start = strtab + st_name
      names.add(data[start:data.index(b'\0', start)].decode('ascii', 'replace'))
  return names


# --- jni_zero names -------------------------------------------------------------------------


def jni_mangle(name):
  """JNI name escaping (jni_zero's common.jni_mangle)."""
  out = []
  for c in name:
    if c == '/':
      out.append('_')
    elif c == '_':
      out.append('_1')
    elif c == ';':
      out.append('_2')
    elif c == '[':
      out.append('_3')
    elif c == '$':
      out.append('_00024')
    elif c.isascii() and c.isalnum():
      out.append(c)
    else:
      out.append('_0%04x' % ord(c))
  return ''.join(out)


def hashed_name(class_slashes, method):
  """jni_zero's J.N name of a non-test native: 'M' + base64(md5(mangled)) with '$_', 8 chars."""
  digest = hashlib.md5(jni_mangle(class_slashes + '/' + method).encode('utf-8')).digest()
  return ('M' + base64.b64encode(digest, altchars=b'$_').decode('ascii')).rstrip('=')[:8]


# --- helpers --------------------------------------------------------------------------------


def jar_classes(jar_bytes):
  with zipfile.ZipFile(io.BytesIO(jar_bytes)) as z:
    return {n: z.read(n) for n in z.namelist() if n.endswith('.class')}


def dir_classes(directory):
  out = {}
  for root, _, files in os.walk(directory):
    for f in files:
      if f.endswith('.class'):
        p = os.path.join(root, f)
        with open(p, 'rb') as fh:
          out[os.path.relpath(p, directory).replace(os.sep, '/')] = fh.read()
  return out


def javac(opts, sources, out_dir, classpath):
  os.makedirs(out_dir)
  argfile = out_dir + '.sources'
  with open(argfile, 'w') as f:
    f.write(''.join('"%s"\n' % s.replace('\\', '\\\\') for s in sorted(sources)))
  cmd = [
      opts.javac, '-J-XX:+PerfDisableSharedMem', '--release', str(opts.release), '-g',
      '-parameters', '-encoding', 'UTF-8', '-sourcepath', '', '-proc:none', '-nowarn',
      '-Xlint:-dep-ann', '-Xlint:-removal', '-classpath', ':'.join(classpath), '-d', out_dir,
      '@' + argfile
  ]
  r = subprocess.run(cmd, capture_output=True, text=True)
  if r.returncode != 0:
    raise Fail('javac failed for %s:\n%s%s' % (os.path.basename(out_dir), r.stdout, r.stderr))
  return dir_classes(out_dir)


def unique_file(candidates, what):
  """The one file among candidates; several with different content fail."""
  by_hash = {}
  for p in sorted(candidates):
    with open(p, 'rb') as f:
      by_hash.setdefault(hashlib.sha256(f.read()).hexdigest(), p)
  if len(by_hash) != 1:
    raise Fail('%s: %d different files:\n  %s' % (what, len(by_hash), '\n  '.join(sorted(candidates))))
  return next(iter(by_hash.values()))


def extract_java(srcjar, dest):
  with zipfile.ZipFile(srcjar) as z:
    for n in z.namelist():
      if n.endswith('.java') and not n.startswith('/') and '..' not in n.split('/'):
        z.extract(n, dest)


def write_zip(entries):
  """entries: (name, bytes, unix mode, compress type). A deterministic zip."""
  buf = io.BytesIO()
  with zipfile.ZipFile(buf, 'w') as z:
    for name, data, mode, compress in entries:
      zi = zipfile.ZipInfo(name, date_time=ZIP_TIME)
      zi.create_system = 3
      zi.external_attr = (0o100000 | mode) << 16
      zi.compress_type = compress
      z.writestr(zi, data)
  return buf.getvalue()


def majors(parsed):
  c = collections.Counter(i['major'] for i in parsed.values())
  return ', '.join('%d (%d classes)' % kv for kv in sorted(c.items()))


# --- the steps ------------------------------------------------------------------------------


def run(opts, report, tmp):
  max_major = 44 + opts.release
  with zipfile.ZipFile(opts.aar) as z:
    aar_infos = z.infolist()
    aar_data = {i.filename: z.read(i.filename) for i in aar_infos}
  if 'classes.jar' not in aar_data:
    raise Fail('the AAR has no classes.jar')
  original = jar_classes(aar_data['classes.jar'])
  infos = {n: parse_class(b) for n, b in original.items()}
  report('build_aar.py classes.jar: %d classes, class file major %s' % (len(original), majors(infos)))
  for n, i in infos.items():
    if i['this'] + '.class' != n:
      raise Fail('%s holds the class %s' % (n, i['this']))
  classpath = opts.classpath.split(':')
  for p in classpath:
    if not os.path.isfile(p):
      raise Fail('classpath file %s is missing' % p)
  # Classes the Java code uses beyond the JDK, the library itself and the given classpath
  # (androidx annotations): taken from the first jar (by path) under --find-jars-in that has each.
  provided = set()
  for p in classpath:
    with zipfile.ZipFile(p) as z:
      provided.update(n[:-len('.class')] for n in z.namelist() if n.endswith('.class'))
  # The library's own classes and the JNI glue this script adds.
  own = {n[:-len('.class')] for n in original} | {J_N, GEN_JNI}
  own |= {n[:-len('$Natives.class')] + 'Jni' for n in original if n.endswith('$Natives.class')}
  external = set()
  for b in original.values():
    external |= {c for c in referenced_classes(b) if c not in own and c not in provided and not c.startswith('java/')}
  found = {}
  for d in opts.find_jars_in:
    for root, _, files in sorted(os.walk(os.path.join(opts.src, d))):
      for f in sorted(files):
        if not f.endswith('.jar') or not external - set(found):
          continue
        p = os.path.join(root, f)
        try:
          with zipfile.ZipFile(p) as z:
            have = {n[:-len('.class')] for n in z.namelist() if n.endswith('.class')}
        except zipfile.BadZipFile:
          continue
        for c in sorted((external - set(found)) & have):
          found[c] = p
  if external - set(found):
    raise Fail('classes the Java code uses that no jar has: %s' % sorted(external - set(found)))
  extra = sorted(set(found.values()))
  classpath += extra
  for p in extra:
    with open(p, 'rb') as f:
      digest = hashlib.sha256(f.read()).hexdigest()
    report('Classpath beyond android.jar: %s (SHA-256 %s) for %s' %
           (os.path.relpath(p, opts.src), digest,
            ', '.join(sorted(c.replace('/', '.') for c, j in found.items() if j == p))))

  # The build's generated srcjars, except placeholders and the final JNI srcjar.
  final_srcjar = os.path.realpath(opts.final_jni_srcjar)
  srcjar_dirs = {}
  for root, _, files in os.walk(os.path.join(opts.out_dir, 'gen')):
    for f in sorted(files):
      p = os.path.realpath(os.path.join(root, f))
      if f.endswith('.srcjar') and not f.endswith('_placeholder.srcjar') and p != final_srcjar:
        srcjar_dirs[p] = None
  for n, p in enumerate(sorted(srcjar_dirs)):
    srcjar_dirs[p] = os.path.join(tmp, 'srcjars', str(n))
    extract_java(p, srcjar_dirs[p])

  # 1. The <Class>Jni classes.
  natives = sorted(n[:-len('$Natives.class')] for n in original if n.endswith('$Natives.class'))
  needed = collections.defaultdict(list)  # srcjar -> [<Class>Jni.java]
  for outer in natives:
    rel = outer + 'Jni.java'
    found = {p: os.path.join(d, rel) for p, d in srcjar_dirs.items() if os.path.isfile(os.path.join(d, rel))}
    if not found:
      raise Fail('no generate_jni srcjar has %s' % rel)
    chosen = unique_file(found.values(), rel)
    needed[next(p for p, f in found.items() if f == chosen)].append(rel)
  original_jar = os.path.join(tmp, 'build_aar-classes.jar')
  with open(original_jar, 'wb') as f:
    f.write(aar_data['classes.jar'])
  glue = {}
  for n, srcjar in enumerate(sorted(needed)):
    d = srcjar_dirs[srcjar]
    placeholder = os.path.join(d, GEN_JNI + '.java')
    if not os.path.isfile(placeholder):
      raise Fail('%s has no %s.java' % (srcjar, GEN_JNI))
    out = javac(opts, [os.path.join(d, r) for r in needed[srcjar]] + [placeholder],
                os.path.join(tmp, 'jni-%d' % n), classpath + [original_jar])
    wanted = [r[:-len('.java')] for r in needed[srcjar]]
    for name, data in out.items():
      base = name[:-len('.class')]
      if any(base == w or base.startswith(w + '$') for w in wanted):
        glue[name] = data
  report('JNI classes: %d Natives interfaces; %d <Class>Jni classes compiled from %d generate_jni '
         'srcjars' % (len(natives), len(glue), len(needed)))

  # 2. The library's classes, again, from their source files.
  wanted_sources = collections.defaultdict(list)  # package/SourceFile -> classes
  for n, i in sorted(infos.items()):
    if not i['source']:
      raise Fail('%s has no SourceFile attribute' % n)
    pkg = n.rsplit('/', 1)[0] + '/' if '/' in n else ''
    wanted_sources[pkg + i['source']].append(n)
  tree = collections.defaultdict(list)
  for sd in opts.source_dirs:
    top = os.path.join(opts.src, sd)
    if not os.path.isdir(top):
      raise Fail('source directory %s is missing' % sd)
    for root, _, files in os.walk(top):
      for f in files:
        if f.endswith('.java'):
          tree[f].append(os.path.join(root, f))
  picked, generated = [], []
  for rel, classes in sorted(wanted_sources.items()):
    base = rel.rsplit('/', 1)[-1]
    cands = [p for p in tree.get(base, []) if p.replace(os.sep, '/').endswith('/' + rel)]
    if not cands:
      cands = [os.path.join(d, rel) for d in srcjar_dirs.values() if os.path.isfile(os.path.join(d, rel))]
      if cands:
        generated.append(rel)
    if not cands:
      raise Fail('no source file %s (for %s)' % (rel, ', '.join(classes)))
    picked.append(unique_file(cands, rel))
  glue_dir = os.path.join(tmp, 'glue')
  for name, data in glue.items():
    os.makedirs(os.path.dirname(os.path.join(glue_dir, name)), exist_ok=True)
    with open(os.path.join(glue_dir, name), 'wb') as f:
      f.write(data)
  rebuilt = javac(opts, picked, os.path.join(tmp, 'library'), classpath + [glue_dir])
  report('Library classes: %d compiled from %d source files (generated by the build: %s)' %
         (len(rebuilt), len(picked), ', '.join(generated) or 'none'))

  # 3. The final JNI srcjar.
  final_dir = os.path.join(tmp, 'final-src')
  extract_java(final_srcjar, final_dir)
  final_sources = [os.path.join(final_dir, c + '.java') for c in (J_N, GEN_JNI)]
  for p in final_sources:
    if not os.path.isfile(p):
      raise Fail('the final JNI srcjar has no %s' % os.path.relpath(p, final_dir))
  final = javac(opts, final_sources, os.path.join(tmp, 'final'), classpath)
  if sorted(final) != sorted([J_N + '.class', GEN_JNI + '.class']):
    raise Fail('unexpected classes from the final JNI srcjar: %s' % sorted(final))

  # 4. Checks.
  if set(rebuilt) != set(original):
    raise Fail('the recompiled classes differ from build_aar.py\'s: missing %s, extra %s' %
               (sorted(set(original) - set(rebuilt)), sorted(set(rebuilt) - set(original))))
  for n in sorted(original):
    a, b = api(infos[n]), api(parse_class(rebuilt[n]))
    if a != b:
      raise Fail('%s changed: %r' % (n, {k: (a[k], b[k]) for k in a if a[k] != b[k]}))
  report('Same as build_aar.py\'s classes.jar: the %d classes, and in each the access flags, super '
         'class, interfaces, source file and every non-synthetic field and method' % len(original))
  if (set(glue) | set(final)) & set(original) or set(glue) & set(final):
    raise Fail('JNI glue clashes with other classes')
  out_classes = dict(rebuilt)
  out_classes.update(glue)
  out_classes.update(final)
  parsed = {n: parse_class(b) for n, b in out_classes.items()}
  too_new = sorted(n for n, i in parsed.items() if i['major'] > max_major)
  if too_new:
    raise Fail('class files above major %d: %s' % (max_major, too_new[:10]))
  report('Class file major of the %d classes: %s (Java %d is %d)' %
         (len(parsed), majors(parsed), opts.release, max_major))
  for outer in natives:
    j = parsed.get(outer + 'Jni.class')
    if not j or outer + '$Natives' not in j['interfaces']:
      raise Fail('%sJni is missing or does not implement %s$Natives' % (outer, outer))

  so_names = [n for n in aar_data if n.startswith('jni/') and n.endswith('.so')]
  if not so_names:
    raise Fail('the AAR has no native libraries')
  exported = {
      n.split('/')[1]: {s for s in exported_symbols(aar_data[n]) if s.startswith(JAVA_PREFIX)}
      for n in so_names
  }
  jn, gen = parsed[J_N + '.class'], parsed[GEN_JNI + '.class']
  jn_methods = {(m[1], m[2]): m[0] for m in jn['methods']}
  jn_natives = sorted(name for (name, _), flags in jn_methods.items() if flags & ACC_NATIVE)
  jn_stubs = sorted(name for (name, _), flags in jn_methods.items()
                    if not flags & ACC_NATIVE and name != '<init>')
  declared = {JAVA_PREFIX + jni_mangle(m) for m in jn_natives}
  for abi in sorted(exported):
    missing = sorted(declared - exported[abi])
    if missing:
      raise Fail('%s: %d J.N native methods have no exported symbol: %s' % (abi, len(missing), missing[:10]))
    report('%-12s all %d J.N native methods are exported as Java_J_N_* (the library exports %d; '
           '%d not declared in J.N)' % (abi, len(jn_natives), len(exported[abi]),
                                       len(exported[abi] - declared)))
  any_abi = set().union(*exported.values())
  gen_methods = {(m[1], m[2]) for m in gen['methods'] if m[1] != '<init>'}
  forwards = {}
  for m in gen_methods:
    to_jn = [c for c in gen['calls'].get(m, ()) if c[0] == J_N]
    if len(to_jn) != 1 or (to_jn[0][1], to_jn[0][2]) not in jn_methods:
      raise Fail('GEN_JNI.%s%s does not forward to one J.N method: %s' % (m[0], m[1], to_jn))
    forwards[m] = to_jn[0][1]
  unbound, called = [], 0
  for outer in natives:
    prefix = jni_mangle(outer) + '_'
    for owner, name, desc in sorted(parsed[outer + 'Jni.class']['refs']):
      if owner != GEN_JNI:
        continue
      if not name.startswith(prefix):
        raise Fail('%sJni calls GEN_JNI.%s, which is not one of its own' % (outer, name))
      method = name[len(prefix):]
      h = hashed_name(outer, method)
      if (name, desc) in gen_methods:
        if forwards[(name, desc)] != h:
          raise Fail('GEN_JNI.%s forwards to J.N.%s; jni_zero\'s hash is %s' % (name, forwards[(name, desc)], h))
        called += 1
      elif JAVA_PREFIX + jni_mangle(h) in any_abi:
        raise Fail('%sJni calls the missing GEN_JNI.%s, but a library exports its native' % (outer, name))
      else:
        unbound.append('%s.%s' % (outer.replace('/', '.'), method))
  report('GEN_JNI: %d methods, each forwarding to one J.N method; the <Class>Jni classes call %d '
         'of them, and each forwards to the J.N name of jni_zero\'s hash' % (len(gen_methods), called))
  report('J.N: %d native methods; %d stubs (they throw): %s' %
         (len(jn_natives), len(jn_stubs), ', '.join(jn_stubs) or 'none'))
  report('Called by a <Class>Jni but in none of the libraries (the Java class is in the jar, its '
         'native code is not; calling it throws NoSuchMethodError): %s' % (', '.join(unbound) or 'none'))

  # 5. The new AAR.
  jar = write_zip([(n, out_classes[n], 0o644, zipfile.ZIP_DEFLATED) for n in sorted(out_classes)])
  entries = []
  for i in aar_infos:
    data = jar if i.filename == 'classes.jar' else aar_data[i.filename]
    entries.append((i.filename, data, 0o755 if i.filename.endswith('.so') else 0o644, i.compress_type))
  aar = write_zip(entries)
  with zipfile.ZipFile(io.BytesIO(aar)) as z:
    if z.namelist() != [i.filename for i in aar_infos]:
      raise Fail('the new AAR\'s entries differ')
    for i in aar_infos:
      if i.filename != 'classes.jar' and z.read(i.filename) != aar_data[i.filename]:
        raise Fail('%s changed while writing the AAR' % i.filename)
  with open(opts.output, 'wb') as f:
    f.write(aar)
  report('New AAR %s: SHA-256 %s; classes.jar %d classes (build_aar.py\'s: %d); the other entries '
         'byte for byte build_aar.py\'s:' % (os.path.basename(opts.output), hashlib.sha256(aar).hexdigest(),
                                             len(out_classes), len(original)))
  for i in aar_infos:
    if i.filename != 'classes.jar':
      report('  %-48s SHA-256 %s' % (i.filename, hashlib.sha256(aar_data[i.filename]).hexdigest()))


def main():
  p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
  p.add_argument('--aar', required=True, help='the AAR build_aar.py wrote')
  p.add_argument('--output', required=True, help='the AAR to write')
  p.add_argument('--report', required=True)
  p.add_argument('--src', required=True, help='the WebRTC checkout (src)')
  p.add_argument('--out-dir', required=True, help='build_aar.py\'s build directory of the first ABI')
  p.add_argument('--final-jni-srcjar', required=True)
  p.add_argument('--javac', required=True)
  p.add_argument('--classpath', required=True, help='android.jar and the jars the Java code uses, ":"-separated')
  p.add_argument('--release', required=True, type=int)
  p.add_argument('--source-dirs', required=True, nargs='+', help='directories under --src')
  p.add_argument('--find-jars-in', nargs='*', default=[], help='directories under --src to look for the jars of other classes the Java code uses')
  opts = p.parse_args()
  lines = []

  def report(line):
    print(line, flush=True)
    lines.append(line)

  tmp = tempfile.mkdtemp(prefix='repack-aar-')
  try:
    r = subprocess.run([opts.javac, '-version'], capture_output=True, text=True)
    report('Java classes and JNI glue of the AAR (scripts/android/repack-aar.py)')
    report('javac: %s, --release %d' % ((r.stdout + r.stderr).strip(), opts.release))
    run(opts, report, tmp)
    report('RESULT: PASS')
    code = 0
  except Fail as e:
    report('ERROR: %s' % e)
    report('RESULT: FAIL')
    code = 1
  finally:
    shutil.rmtree(tmp, ignore_errors=True)
  with open(opts.report, 'w') as f:
    f.write('\n'.join(lines) + '\n')
  return code


if __name__ == '__main__':
  sys.exit(main())
