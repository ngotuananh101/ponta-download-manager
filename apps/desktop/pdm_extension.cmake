# Keep browser registration pointed at <bundle>/extension on both platforms.
set(PDM_EXTENSION_DIST "${CMAKE_CURRENT_LIST_DIR}/../../integrations/browser-extension/dist")

# Check at install time: Visual Studio uses one CMake configuration for
# multiple build types, and dist may be staged after CMake configures.
install(CODE "
  string(TOLOWER \"\${CMAKE_INSTALL_CONFIG_NAME}\" pdm_config)
  if(pdm_config STREQUAL \"release\")
    foreach(page manifest.json popup.html options.html)
      if(NOT EXISTS \"${PDM_EXTENSION_DIST}/\${page}\")
        message(FATAL_ERROR \"Browser extension build is missing. From integrations/browser-extension run 'npm ci' and 'npm run build'.\")
      endif()
    endforeach()
  endif()
  " COMPONENT Runtime)

# Windows encodes the executable directory as a generator expression in the
# configured prefix. Expand it in DESTINATION, like the other bundle rules.
install(DIRECTORY "${PDM_EXTENSION_DIST}/"
  DESTINATION "${CMAKE_INSTALL_PREFIX}/extension"
  COMPONENT Runtime
  OPTIONAL)
