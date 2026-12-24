# Generate NativeAOT runtime directives (rd.xml) so protobuf-net's reflection-built serializers have native code
# for every value type SteamKit2's generated messages use in repeated fields (List<T>, T = primitive or enum).
# protobuf-net builds, per such T: RepeatedSerializer.CreateList<T>() and RepeatedDecorator<List<T>, T>.
# Usage: gen_rdxml.py <SteamKit2 source dir> <out rd.xml>
import os
import re
import sys

root, out = sys.argv[1], sys.argv[2]
CORELIB = 'System.Private.CoreLib'
prims = {'uint': 'System.UInt32', 'ulong': 'System.UInt64', 'int': 'System.Int32', 'long': 'System.Int64',
         'float': 'System.Single', 'double': 'System.Double', 'bool': 'System.Boolean', 'byte': 'System.Byte',
         'short': 'System.Int16', 'ushort': 'System.UInt16'}
enums = {}   # simple name -> full name
lists = set()
pat = re.compile(r'^\s*namespace\s+([\w.]+)|^([ \t]*)public\s+enum\s+(\w+)(?:\s*:\s*(\w+))?|List<([\w.]+)>', re.M)
bases = {}   # full enum name -> underlying type keyword
for dp, _, fs in os.walk(root):
    for f in fs:
        if not f.endswith('.cs'):
            continue
        s = open(os.path.join(dp, f), encoding='utf-8', errors='replace').read()
        ns = None
        for m in pat.finditer(s):
            if m.group(1):
                ns = m.group(1)
            elif m.group(3):
                full = f'{ns}.{m.group(3)}' if ns else m.group(3)
                enums.setdefault(m.group(3), full)
                # only top-level enums of the generated protobuf code (nested ones would need Outer+Inner names)
                if ns and ns.startswith('SteamKit2.Internal') and len(m.group(2).expandtabs(4)) <= 4:
                    bases[full] = m.group(4) or 'int'
            else:
                lists.add(m.group(5))

types = set()  # assembly-qualified names
for t in lists:
    simple = t.split('.')[-1]
    if t in prims:
        types.add(f'{prims[t]}, {CORELIB}')
    elif simple in enums and '.GC.' not in enums[simple]:  # GC (game coordinator) protos aren't in SteamKit2.dll
        types.add(f'{enums[simple]}, SteamKit2')
for p in ('System.UInt32', 'System.UInt64', 'System.Int32', 'System.Int64', 'System.Single', 'System.Double',
          'System.Boolean'):
    types.add(f'{p}, {CORELIB}')

lines = ['<Directives xmlns="http://schemas.microsoft.com/netfx/2013/01/metadata">', '  <Application>',
         '    <Assembly Name="protobuf-net.Core">', '      <Type Name="ProtoBuf.Serializers.RepeatedSerializer">']
for t in sorted(types):
    lines += ['        <Method Name="CreateList">', f'          <GenericArgument Name="{t}" />', '        </Method>']
lines += ['      </Type>']
# protobuf-net.Core also builds an EnumSerializer per enum field type (CreateInt32<TEnum> etc.), by reflection.
create = {'int': 'CreateInt32', 'uint': 'CreateUInt32', 'long': 'CreateInt64', 'ulong': 'CreateUInt64',
          'short': 'CreateInt16', 'ushort': 'CreateUInt16', 'byte': 'CreateByte', 'sbyte': 'CreateSByte'}
lines.append('      <Type Name="ProtoBuf.Serializers.EnumSerializer">')
enum_count = 0
for full in sorted(bases):
    if '.GC.' in full or not full.startswith('SteamKit2') or bases[full] not in create:
        continue
    enum_count += 1
    lines += [f'        <Method Name="{create[bases[full]]}">', f'          <GenericArgument Name="{full}, SteamKit2" />',
              '        </Method>']
lines += ['      </Type>']
# TypeHelper<T> asks StructValueChecker<T> for each repeated value type when writing a message (by reflection).
for t in sorted(types):
    lines.append(f'      <Type Name="ProtoBuf.Internal.StructValueChecker`1[[{t}]]" Dynamic="Required All" />')
    lines.append(f'      <Type Name="ProtoBuf.Internal.TypeHelper`1[[{t}]]" Dynamic="Required All" />')
lines += ['    </Assembly>', '    <Assembly Name="protobuf-net">']  # decorators live here
for t in sorted(types):
    lst = f'System.Collections.Generic.List`1[[{t}]], {CORELIB}'
    lines.append(f'      <Type Name="ProtoBuf.Internal.Serializers.RepeatedDecorator`2[[{lst}],[{t}]]" '
                 'Dynamic="Required All" />')
lines += ['    </Assembly>', '  </Application>', '</Directives>', '']
open(out, 'w').write('\n'.join(lines))
print(len(types), 'repeated value types;', enum_count, 'enum serializers')
