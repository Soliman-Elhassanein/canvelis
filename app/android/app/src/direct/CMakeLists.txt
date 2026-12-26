cmake_minimum_required(VERSION 3.22)
project(web_filter C)
add_library(web_filter SHARED filter.c)
target_link_libraries(web_filter dl)
