import importlib.util
import pathlib


solver = importlib.util.find_spec('osbuild.solver.dnf')
if not solver or not solver.origin:
    raise SystemExit('The pinned image builder does not provide the DNF solver')
source_file = pathlib.Path(solver.origin)
source = source_file.read_text(encoding='utf8')
before = '''                repos_dir = os.path.join(self.root_dir, "etc/yum.repos.d")
                self.base.conf.reposdir = repos_dir
'''
after = '''                self.base.conf.reposdir = [
                    os.path.join(self.root_dir, path)
                    for path in ("etc/yum.repos.d", "etc/distro.repos.d", "usr/share/dnf5/repos.d")
                ]
'''
if source.count(before) != 1:
    raise SystemExit('The pinned builder solver no longer matches the expected repository search path')
result = source.replace(before, after)
compile(result, str(source_file), 'exec')
source_file.write_text(result, encoding='utf8')
