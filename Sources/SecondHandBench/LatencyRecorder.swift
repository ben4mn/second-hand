import SecondHandCore

// `LatencyRecorder` moved to SecondHandCore so SecondHandAgent can use it without
// depending on Bench. These aliases keep `SecondHandBench.LatencyRecorder` working.

public typealias LatencyRecorder = SecondHandCore.LatencyRecorder
public typealias StageSummary = SecondHandCore.StageSummary
public typealias LatencyReport = SecondHandCore.LatencyReport
