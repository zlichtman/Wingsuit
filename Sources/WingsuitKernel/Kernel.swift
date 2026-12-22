// WingsuitKernel holds what needs no window, no screen and no microphone, so it can be tested
// without launching anything. It imports Foundation and CoreGraphics only. Declarations the app
// uses are `package`, never `public`: nothing outside this package links against them.
