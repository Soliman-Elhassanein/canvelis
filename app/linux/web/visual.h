#pragma once

#include <fcntl.h>
#include <linux/magic.h>
#include <sched.h>
#include <sys/statfs.h>
#include <unistd.h>

#include <cstdlib>
#include <fstream>
#include <string>

namespace {

bool MapUser(const char* file, const std::string& value) {
  const int fd = open(file, O_WRONLY | O_CLOEXEC);
  if (fd < 0) return false;
  const auto bytes = write(fd, value.data(), value.size());
  close(fd);
  return bytes == static_cast<ssize_t>(value.size());
}

bool IsolateVisual() {
  const char* root = getenv("RUNTIME_DIRECTORY");
  struct statfs fs {};
  if (!root || statfs(root, &fs) || fs.f_type != TMPFS_MAGIC || chdir(root)) return false;
  std::string group;
  std::getline(std::ifstream("/proc/self/cgroup"), group);
  if (!group.starts_with("0::/")) return false;
  const auto path = "/sys/fs/cgroup" + group.substr(3);
  unsigned long long limit = 0;
  if (!(std::ifstream(path + "/memory.max") >> limit) || limit > 1073741824) return false;
  for (const char* key : {"HOME", "TMPDIR", "XDG_CACHE_HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME"}) {
    if (setenv(key, root, 1)) return false;
  }
  for (const char* key : {"DISPLAY", "WAYLAND_DISPLAY", "DBUS_SESSION_BUS_ADDRESS", "XDG_RUNTIME_DIR"}) unsetenv(key);
  const auto uid = std::to_string(getuid());
  const auto gid = std::to_string(getgid());
  return unshare(CLONE_NEWUSER | CLONE_NEWNET) == 0 && MapUser("/proc/self/setgroups", "deny") &&
      MapUser("/proc/self/uid_map", uid + " " + uid + " 1") && MapUser("/proc/self/gid_map", gid + " " + gid + " 1");
}

}
