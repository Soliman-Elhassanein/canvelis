#include "my_application.h"

#include <cstdio>
#include <cstdlib>

int main(int argc, char** argv) {
  MyApplication* app = my_application_new();
  const int status = g_application_run(G_APPLICATION(app), argc, argv);
  g_object_unref(app);
  std::fflush(nullptr);
  std::_Exit(status);
}
