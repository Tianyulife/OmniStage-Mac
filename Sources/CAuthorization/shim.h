#include <Security/Authorization.h>
#include <stdio.h>
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static inline OSStatus ost_authorized_capture(const char *path, char *const *args, FILE **pipe) {
    AuthorizationRef auth = NULL;
    OSStatus status = AuthorizationCreate(NULL, kAuthorizationEmptyEnvironment, kAuthorizationFlagDefaults, &auth);
    if (status == errAuthorizationSuccess) {
        status = AuthorizationExecuteWithPrivileges(auth, path, kAuthorizationFlagDefaults, args, pipe);
        AuthorizationFree(auth, kAuthorizationFlagDefaults);
    }
    return status;
}
#pragma clang diagnostic pop
