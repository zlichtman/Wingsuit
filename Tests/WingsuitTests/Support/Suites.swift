import Testing

/// Every check runs inside this one suite, one test at a time: they share UserDefaults.standard,
/// LMStudioActivity.shared and the screen. Each group of tests is a suite nested in it
/// (`extension AllChecks { @Suite struct Control … }`), and `.serialized` holds for every suite inside.
@Suite(.serialized) struct AllChecks {}
