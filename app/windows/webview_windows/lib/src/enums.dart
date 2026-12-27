enum LoadingState { none, loading, navigationCompleted }

enum PointerButton { none, primary, secondary, tertiary }

enum WebviewPointerEventKind { activate, down, enter, leave, up, update }

enum WebviewPermissionKind {
  unknown,
  microphone,
  camera,
  geoLocation,
  notifications,
  otherSensors,
  clipboardRead
}

enum WebviewPermissionDecision { none, allow, deny }

enum WebviewPopupWindowPolicy { allow, deny, sameWindow }

enum WebviewHostResourceAccessKind { deny, allow, denyCors }

enum WebErrorStatus {
	WebErrorStatusUnknown,
	WebErrorStatusCertificateCommonNameIsIncorrect,
	WebErrorStatusCertificateExpired,
	WebErrorStatusClientCertificateContainsErrors,
	WebErrorStatusCertificateRevoked,
	WebErrorStatusCertificateIsInvalid,
	WebErrorStatusServerUnreachable,
	WebErrorStatusTimeout,
	WebErrorStatusErrorHTTPInvalidServerResponse,
	WebErrorStatusConnectionAborted,
	WebErrorStatusConnectionReset,
	WebErrorStatusDisconnected,
	WebErrorStatusCannotConnect,
	WebErrorStatusHostNameNotResolved,
	WebErrorStatusOperationCanceled,
	WebErrorStatusRedirectFailed,
	WebErrorStatusUnexpectedError,
	WebErrorStatusValidAuthenticationCredentialsRequired,
	WebErrorStatusValidProxyAuthenticationRequired,
}
