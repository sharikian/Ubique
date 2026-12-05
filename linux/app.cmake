set(APP_DIR "${CMAKE_CURRENT_SOURCE_DIR}/app")

target_link_libraries(${BINARY_NAME} PRIVATE
        "${APP_DIR}/libXray.so"
)
install(FILES "${APP_DIR}/libXray.so"
        DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
        COMPONENT Runtime)

install(PROGRAMS
        "${APP_DIR}/OneXrayCore"
        "${APP_DIR}/npv-closed-import"
        DESTINATION "${CMAKE_INSTALL_PREFIX}"
        COMPONENT Runtime)

# Include the MIME definition in the bundle for Linux package install hooks.
install(FILES "${CMAKE_CURRENT_SOURCE_DIR}/npvt.xml"
        DESTINATION "${CMAKE_INSTALL_PREFIX}" COMPONENT Runtime)
