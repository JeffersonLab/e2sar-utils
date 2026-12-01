project('e2sar-utils', 'cpp',
  version : files('VERSION.txt'),
  default_options : [
    'warning_level=3',
    'cpp_std=c++17',
    'buildtype=debugoptimized'
  ]
)

# C++ compiler
cxx = meson.get_compiler('cpp')

# Newer Xcode SDKs (macOS 15.4+) removed _LIBCPP_ENABLE_ASSERTIONS; undefine it
# so meson's b_ndebug=false doesn't break the build on updated toolchains.
add_project_arguments('-U_LIBCPP_ENABLE_ASSERTIONS', language: 'cpp')

# Compile-time dependencies
# Boost dependencies: program_options used by root-reader, others required by e2sar
# Note: Boost doesn't provide .pc files, so we must declare them explicitly even though
# e2sar.pc lists them in Requires (which pkg-config cannot resolve for Boost)
boost_program_options_dep = dependency('boost', modules: ['program_options'], version : '>=1.89.0')
boost_log_dep = dependency('boost', modules: ['log'], version : '>=1.89.0')
boost_url_dep = dependency('boost', modules: ['url'], version : '>=1.89.0')
boost_thread_dep = dependency('boost', modules: ['thread'], version : '>=1.89.0')
boost_chrono_dep = dependency('boost', modules: ['chrono'], version : '>=1.89.0')
boost_filesystem_dep = dependency('boost', modules: ['filesystem'], version : '>=1.89.0')
threads_dep = dependency('threads')

# Runtime dependencies
grpc_dep = dependency('grpc++', version : '>=1.74.1', required : true)
protobuf_dep = dependency('protobuf', required : true)

# ROOT dependency for particle physics data
root_dep = dependency('ROOT',
                      method: 'pkg-config',
                      required: false,
                      components: ['Core', 'RIO', 'Tree'])

if not root_dep.found()
  # Fallback to root-config
  root_config = find_program('root-config', required: true)
  root_cflags = run_command(root_config, '--cflags', check: true).stdout().strip()
  root_libs = run_command(root_config, '--libs', check: true).stdout().strip()

  root_dep = declare_dependency(
    compile_args: root_cflags.split(),
    link_args: root_libs.split()
  )
endif

# E2SAR dependency - EJFAT Event Segmentation And Reassembly
# The e2sar.pc now has Boost linker flags in Libs.private and grpc++/protobuf in Requires
# We still need to declare Boost modules explicitly for header paths (Boost has no .pc files)
# Pinned to 0.4.0rc1+: e2sar-root relies on the 0.4 API (no ReassemblerFlags::withLBHeader).
# Note meson orders a release below its rc (0.4.0 < 0.4.0rc1); bump this when 0.4.0 is out.
e2sar_dep = dependency('e2sar', method: 'pkg-config', version: '>=0.4.0rc1', required: true)

# Collect all dependencies
# Note: Boost modules declared for headers (no .pc files), linker flags come from e2sar.pc
project_deps = [
  boost_program_options_dep,
  boost_log_dep,
  boost_url_dep,
  boost_thread_dep,
  boost_chrono_dep,
  boost_filesystem_dep,
  threads_dep,
  root_dep,
  e2sar_dep
]

# Include directories
inc_dir = include_directories('include')

# Subdirectories
subdir('include')
subdir('src')
subdir('bin')
subdir('tests')

# Summary
summary({
  'prefix': get_option('prefix'),
  'bindir': get_option('bindir'),
  'libdir': get_option('libdir'),
  'datadir': get_option('datadir'),
}, section: 'Directories')

summary({
  'Build type': get_option('buildtype'),
  'C++ standard': get_option('cpp_std'),
}, section: 'Configuration')
