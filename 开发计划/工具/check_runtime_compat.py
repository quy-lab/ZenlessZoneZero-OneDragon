"""精确兼容检查：新代码新增的导入，本机集成启动器自带的运行库能不能导入。

做法和官方 CI（tools/ci/check_runtime_compatibility.py）完全一样：
从 OneDragon-RuntimeLauncher.exe 里取出打包的模块，用同版本的 Python 加载 .runtime 里的
标准库、扩展模块和 DLL，再逐个导入「新清单比打包清单多出来的」导入项。

这里不复制官方代码，而是直接加载仓库里的官方 CI 脚本调用它的检查函数，
所以官方修了检查逻辑，这边自动跟上。官方脚本改名或函数签名变了，就返回 3，
由 safe_update.ps1 退回简单规则。

退出码：
    0  兼容
    2  不兼容（有新增导入在当前运行库里导入失败）
    3  检查不了（缺文件、官方脚本变了、检查进程出错等）

用法（需要和集成启动器同为 Python 3.11 的解释器，例如项目的 .venv）：
    .venv\\Scripts\\python.exe -I check_runtime_compat.py --repo-root D:\\ZZZ-OneDragon
        --target-manifest <新清单文件> --work-dir <临时目录>
"""

import argparse
import importlib.util
import shutil
import sys
from pathlib import Path
from types import ModuleType

CI_SCRIPT = Path('tools') / 'ci' / 'check_runtime_compatibility.py'
EXIT_COMPATIBLE = 0
EXIT_INCOMPATIBLE = 2
EXIT_UNKNOWN = 3


def _load_ci_module(repo_root: Path) -> ModuleType | None:
    """按路径加载官方 CI 检查脚本；不存在或加载失败时返回 None。"""
    script = repo_root / CI_SCRIPT
    if not script.is_file():
        print(f'找不到官方检查脚本：{script}')
        return None
    spec = importlib.util.spec_from_file_location('od_runtime_compat_ci', script)
    if spec is None or spec.loader is None:
        print(f'无法加载官方检查脚本：{script}')
        return None
    module = importlib.util.module_from_spec(spec)
    try:
        spec.loader.exec_module(module)
    except Exception as error:
        print(f'加载官方检查脚本出错：{error}')
        return None
    return module


def main() -> int:
    """执行检查并返回退出码。"""
    parser = argparse.ArgumentParser(description='检查新代码的新增导入能否在本机集成启动器的运行库里导入')
    parser.add_argument('--repo-root', type=Path, required=True, help='仓库根目录（提供官方 CI 脚本和 src）')
    parser.add_argument('--runtime-root', type=Path, default=None,
                        help='集成启动器所在目录（含 OneDragon-RuntimeLauncher.exe 和 .runtime），默认同仓库根目录')
    parser.add_argument('--target-manifest', type=Path, required=True, help='新代码的模块清单文件')
    parser.add_argument('--work-dir', type=Path, required=True, help='临时目录，会被清空重建')
    args = parser.parse_args()

    if sys.version_info[:2] != (3, 11):
        print(f'需要 Python 3.11，当前是 {sys.version.split()[0]}')
        return EXIT_UNKNOWN

    repo_root: Path = args.repo_root.resolve()
    runtime_root: Path = (args.runtime_root or args.repo_root).resolve()
    target_manifest: Path = args.target_manifest.resolve()
    work_dir: Path = (args.work_dir / 'precise').resolve()

    if not target_manifest.is_file():
        print(f'找不到新代码的模块清单：{target_manifest}')
        return EXIT_UNKNOWN
    if not (runtime_root / 'OneDragon-RuntimeLauncher.exe').is_file():
        print(f'找不到集成启动器：{runtime_root / "OneDragon-RuntimeLauncher.exe"}')
        return EXIT_UNKNOWN

    module = _load_ci_module(repo_root)
    check = getattr(module, '_check_with_runtime', None) if module is not None else None
    if check is None:
        print('官方检查脚本里没有 _check_with_runtime，可能已改版')
        return EXIT_UNKNOWN

    try:
        if work_dir.exists():
            shutil.rmtree(work_dir)
        work_dir.mkdir(parents=True)
        result = check(runtime_root, repo_root, target_manifest, work_dir)
    except Exception as error:
        print(f'检查过程出错：{type(error).__name__}: {error}')
        return EXIT_UNKNOWN
    finally:
        shutil.rmtree(work_dir, ignore_errors=True)

    for stream in (result.stdout, result.stderr):
        if stream:
            print(stream.decode('utf-8', errors='replace').rstrip())

    if result.returncode == 0:
        print('精确检查：兼容')
        return EXIT_COMPATIBLE
    if result.returncode == 2:
        print('精确检查：不兼容')
        return EXIT_INCOMPATIBLE
    print(f'精确检查进程异常退出，退出码 {result.returncode}')
    return EXIT_UNKNOWN


if __name__ == '__main__':
    sys.stdout.reconfigure(encoding='utf-8')
    sys.exit(main())
