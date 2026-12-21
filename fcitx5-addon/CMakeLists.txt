# pinyin-ime 的 Fcitx5 addon：把 libime 拼音引擎接进 Fcitx5 输入法框架。
# 外部 addon（与 fcitx5 主程序分离编译，产出 libpinyinime.so + pinyinime.conf）。
#
# 沙箱内验证编译：
#   cmake -S fcitx5-addon -B fcitx5-addon/build -G Ninja -DCMAKE_BUILD_TYPE=Release \
#     -DCMAKE_PREFIX_PATH="$OPT/fcitx5;$OPT/libime;$ENV"
#   cmake --build fcitx5-addon/build
#   DESTDIR=$PWD/fcitx5-addon/stage cmake --install fcitx5-addon/build
#
# 实机（Ubuntu 26.04）用法见 README「Fcitx5 addon：实机安装」。
cmake_minimum_required(VERSION 3.16)

# 版本号唯一来源是仓库根目录 VERSION。必须在 project() 之前读取：
# project(... VERSION ...) 只接受字面量，旧写法 project(VERSION 0.9.126) 导致版本永远停在 0.9.126。
file(STRINGS "${CMAKE_CURRENT_SOURCE_DIR}/../VERSION" PINYINIME_VERSION LIMIT_COUNT 1)
string(STRIP "${PINYINIME_VERSION}" PINYINIME_VERSION)
if(NOT PINYINIME_VERSION)
  message(FATAL_ERROR "仓库根 VERSION 为空或不存在")
endif()
project(pinyinime VERSION ${PINYINIME_VERSION} LANGUAGES CXX)

# v0.9.576：让 cmake 把仓库根 VERSION 当作 configure 依赖。
# 否则改了 VERSION 之后增量 build 不会重跑 configure，
# pinyinime.conf 里的 Version= 就停在旧版本（打包时被 validate_addon_conf 拒掉，
# 报「conf 的 Version 与 VERSION 不一致」却看不出是缓存问题）。
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS
    "${CMAKE_CURRENT_SOURCE_DIR}/../VERSION")

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

find_package(Fcitx5Core REQUIRED)
find_package(Fcitx5Config REQUIRED)
find_package(Fcitx5Utils REQUIRED)
find_package(LibIMEPinyin REQUIRED)

# 注意：不要再写 set(PINYINIME_VERSION ${PROJECT_VERSION}) 之类的覆盖行，
# 否则会把上面从 VERSION 读到的值改回 project() 里的旧版本。

# 兼容宏：旧版 fcitx5 的 add_fcitx5_addon 在 5.1.x 已移除，改为等价的现代写法：
# MODULE 库（去 lib 前缀）+ install 到 addon 目录 + conf 里 Type=SharedLibrary。
if(NOT COMMAND add_fcitx5_addon)
  set(FCITX_ADDON_TYPE "SharedLibrary")  # 供 pinyinime.conf.in 的 @FCITX_ADDON_TYPE@ 使用
  function(add_fcitx5_addon name)
    add_library(${name} MODULE ${ARGN})
    set_target_properties(${name} PROPERTIES PREFIX "lib")
  endfunction()
endif()
add_fcitx5_addon(pinyinime pinyinime.cpp ../cpp/pinyin_corrector.cpp
                 ../cpp/cloud_pinyin.cpp ../cpp/char_lm.cpp)

find_package(CURL REQUIRED)
find_package(Threads REQUIRED)

target_link_libraries(pinyinime PRIVATE
    Fcitx5::Core
    Fcitx5::Config
    Fcitx5::Utils
    LibIME::Pinyin
    LibIME::Core
    CURL::libcurl
    Threads::Threads)

target_include_directories(pinyinime PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}
    ${CMAKE_CURRENT_SOURCE_DIR}/../cpp)  # 共享 emoji_list.h / cloud_pinyin.h

install(TARGETS pinyinime DESTINATION "${FCITX_INSTALL_ADDONDIR}")

# 无翻译版本：直接 configure 出最终 conf，避免依赖 gettext/msgfmt。
configure_file(pinyinime.conf.in pinyinime.conf @ONLY)
install(FILES "${CMAKE_CURRENT_BINARY_DIR}/pinyinime.conf"
        DESTINATION "${FCITX_INSTALL_PKGDATADIR}/addon")
install(FILES pinyinime.inputmethod
        DESTINATION "${FCITX_INSTALL_PKGDATADIR}/inputmethod")
# v0.9.222：并发正确性门禁。默认不构建；显式 -DPINYINIME_BUILD_TSAN_TEST=ON
# 才编出独立的 TSan 自测可执行文件，产品 .so 不定义 PINYINIME_ENABLE_TEST_HOOKS。
option(PINYINIME_BUILD_TSAN_TEST "Build shadow worker TSan self-test" OFF)
if(PINYINIME_BUILD_TSAN_TEST)
  add_executable(shadow_tsan_test
      shadow_tsan_test.cpp
      pinyinime.cpp
      ../cpp/pinyin_corrector.cpp
      ../cpp/cloud_pinyin.cpp
      ../cpp/char_lm.cpp)
  target_compile_definitions(shadow_tsan_test PRIVATE
      PINYINIME_ENABLE_TEST_HOOKS)
  target_include_directories(shadow_tsan_test PRIVATE
      ${CMAKE_CURRENT_SOURCE_DIR}
      ${CMAKE_CURRENT_SOURCE_DIR}/../cpp)
  target_link_libraries(shadow_tsan_test PRIVATE
      Fcitx5::Core
      Fcitx5::Config
      Fcitx5::Utils
      LibIME::Pinyin
      LibIME::Core
      CURL::libcurl
      Threads::Threads)
  target_compile_options(shadow_tsan_test PRIVATE
      -fsanitize=thread -fno-omit-frame-pointer -O1 -g)
  target_link_options(shadow_tsan_test PRIVATE -fsanitize=thread)
endif()
