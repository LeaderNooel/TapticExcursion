import Foundation
import XCTest
@testable import TapticExcursion

final class SubBassDSPProcessorTests: XCTestCase {

    private func generateSine(
        frequencyHz: Double,
        amplitude: Float = 0.5,
        sampleRate: Double = 48_000.0,
        frameCount: Int,
        phase: inout Double
    ) -> [Float] {
        var samples = [Float](repeating: 0, count: frameCount)
        let phaseStep = 2.0 * .pi * frequencyHz / sampleRate
        for i in 0..<frameCount {
            samples[i] = amplitude * Float(sin(phase))
            phase += phaseStep
        }
        return samples
    }

    func testPresetSpecifications() {
        let palm = TactileMode.palm.presetParameters
        XCTAssertEqual(palm.lowPassCutoffHz, 75.0, accuracy: 1e-6)
        XCTAssertEqual(palm.activeBandMinHz, 25.0, accuracy: 1e-6)
        XCTAssertEqual(palm.activeBandMaxHz, 75.0, accuracy: 1e-6)
        XCTAssertEqual(palm.sub55BoostDB, 4.0, accuracy: 1e-6)
        XCTAssertEqual(palm.gainCeiling, 0.65, accuracy: 1e-6)
        XCTAssertEqual(palm.masterIntensity, 0.65, accuracy: 1e-6)

        let desk = TactileMode.deskResonator.presetParameters
        XCTAssertEqual(desk.lowPassCutoffHz, 85.0, accuracy: 1e-6)
        XCTAssertEqual(desk.activeBandMinHz, 32.0, accuracy: 1e-6)
        XCTAssertEqual(desk.activeBandMaxHz, 85.0, accuracy: 1e-6)
        XCTAssertEqual(desk.sub55BoostDB, 7.5, accuracy: 1e-6)
        XCTAssertEqual(desk.gainCeiling, 0.95, accuracy: 1e-6)
        XCTAssertEqual(desk.masterIntensity, 0.95, accuracy: 1e-6)
    }

    func testButterworthLowPassAttenuation() {
        let params = DSPParameters(
            lowPassCutoffHz: 75.0,
            activeBandMinHz: 20.0,
            activeBandMaxHz: 75.0,
            sub55BoostDB: 0.0,
            masterIntensity: 0.80,
            gainCeiling: 0.80
        )

        let passProcessor = SubBassDSPProcessor(sampleRate: 48_000.0, parameters: params)
        var phase50 = 0.0
        var passOutput = DSPFrameOutput(
            dominantFrequencyHz: 0, rawSubBassRMS: 0, transientAmount: 0,
            limitedAmplitude: 0, thermalGain: 1, isThermalThrottling: false,
            shouldActuate: false, recommendedPacketDurationMs: 13
        )
        for _ in 0..<50 {
            let hop = generateSine(frequencyHz: 50.0, amplitude: 0.5, frameCount: passProcessor.hopSize, phase: &phase50)
            passOutput = passProcessor.processFrame(hop)
        }

        let stopProcessor = SubBassDSPProcessor(sampleRate: 48_000.0, parameters: params)
        var phase300 = 0.0
        var stopOutput = passOutput
        for _ in 0..<50 {
            let hop = generateSine(frequencyHz: 300.0, amplitude: 0.5, frameCount: stopProcessor.hopSize, phase: &phase300)
            stopOutput = stopProcessor.processFrame(hop)
        }

        let attenuationDB = 20.0 * log10(Double(max(1e-7, stopOutput.rawSubBassRMS)) / Double(max(1e-7, passOutput.rawSubBassRMS)))
        XCTAssertGreaterThan(passOutput.rawSubBassRMS, 0.25)
        XCTAssertLessThan(attenuationDB, -40.0, "Expected >40 dB attenuation two octaves above 75 Hz cutoff, got \(attenuationDB) dB")
        XCTAssertFalse(stopOutput.shouldActuate)
    }

    func testTracks808PitchGlide() {
        let params = DSPParameters(
            lowPassCutoffHz: 95.0,
            activeBandMinHz: 20.0,
            activeBandMaxHz: 95.0,
            sub55BoostDB: 4.0,
            masterIntensity: 0.85,
            gainCeiling: 0.85
        )
        let processor = SubBassDSPProcessor(sampleRate: 48_000.0, parameters: params)

        for targetHz in [65.0, 48.0, 32.0] {
            processor.resetState()
            var phase = 0.0
            var last = DSPFrameOutput(
                dominantFrequencyHz: 0, rawSubBassRMS: 0, transientAmount: 0,
                limitedAmplitude: 0, thermalGain: 1, isThermalThrottling: false,
                shouldActuate: false, recommendedPacketDurationMs: 13
            )
            for _ in 0..<32 {
                let hop = generateSine(frequencyHz: targetHz, amplitude: 0.4, frameCount: processor.hopSize, phase: &phase)
                last = processor.processFrame(hop)
            }
            XCTAssertTrue(last.shouldActuate)
            XCTAssertEqual(last.dominantFrequencyHz, targetHz, accuracy: 1.5, "Expected tracked frequency near \(targetHz) Hz, got \(last.dominantFrequencyHz) Hz")
        }
    }

    func testSub55LowShelfBoost() {
        let flatParams = DSPParameters(
            lowPassCutoffHz: 85.0,
            activeBandMinHz: 25.0,
            activeBandMaxHz: 85.0,
            sub55BoostDB: 0.0,
            masterIntensity: 0.90,
            gainCeiling: 0.90
        )
        var boostedParams = flatParams
        boostedParams.sub55BoostDB = 7.5

        let flatProc = SubBassDSPProcessor(sampleRate: 48_000.0, parameters: flatParams)
        let boostProc = SubBassDSPProcessor(sampleRate: 48_000.0, parameters: boostedParams)

        var phaseA = 0.0
        var phaseB = 0.0
        var flatRMS: Float = 0
        var boostRMS: Float = 0
        for _ in 0..<50 {
            flatRMS = flatProc.processFrame(generateSine(frequencyHz: 35.0, amplitude: 0.2, frameCount: flatProc.hopSize, phase: &phaseA)).rawSubBassRMS
            boostRMS = boostProc.processFrame(generateSine(frequencyHz: 35.0, amplitude: 0.2, frameCount: boostProc.hopSize, phase: &phaseB)).rawSubBassRMS
        }

        let gainDB = 20.0 * log10(Double(boostRMS) / Double(max(1e-7, flatRMS)))
        XCTAssertGreaterThan(gainDB, 5.0)
        XCTAssertLessThan(gainDB, 8.5)
    }

    func testTransientOnsetBoost() {
        let params = TactileMode.palm.presetParameters
        let processor = SubBassDSPProcessor(sampleRate: 48_000.0, parameters: params)
        let silence = [Float](repeating: 0.0, count: processor.hopSize)
        for _ in 0..<5 {
            _ = processor.processFrame(silence)
        }

        var phase = 0.0
        var peakTransient: Float = 0
        for _ in 0..<4 {
            let kickHop = generateSine(frequencyHz: 55.0, amplitude: 0.65, frameCount: processor.hopSize, phase: &phase)
            let out = processor.processFrame(kickHop)
            peakTransient = max(peakTransient, out.transientAmount)
        }
        XCTAssertGreaterThan(peakTransient, 0.25)

        var steadyOutput = DSPFrameOutput(
            dominantFrequencyHz: 0, rawSubBassRMS: 0, transientAmount: 0,
            limitedAmplitude: 0, thermalGain: 1, isThermalThrottling: false,
            shouldActuate: false, recommendedPacketDurationMs: 13
        )
        for _ in 0..<80 {
            let sustainHop = generateSine(frequencyHz: 55.0, amplitude: 0.65, frameCount: processor.hopSize, phase: &phase)
            steadyOutput = processor.processFrame(sustainHop)
        }
        XCTAssertLessThan(steadyOutput.transientAmount, 0.05)
    }

    func testSoftKneeLimiterBounds() {
        let palmCeiling = 0.65
        XCTAssertEqual(SubBassDSPProcessor.softKneeLimit(0.30, ceiling: palmCeiling), 0.30, accuracy: 1e-6)
        let hardDrive = SubBassDSPProcessor.softKneeLimit(5.0, ceiling: palmCeiling)
        XCTAssertLessThanOrEqual(hardDrive, palmCeiling)
        XCTAssertGreaterThan(hardDrive, palmCeiling * 0.95)
        XCTAssertEqual(SubBassDSPProcessor.softKneeLimit(0.5, ceiling: 0.0), 0.0)
    }

    func testThermalDutyCycleGovernor() {
        let deskParams = TactileMode.deskResonator.presetParameters
        let processor = SubBassDSPProcessor(sampleRate: 48_000.0, parameters: deskParams)
        var phase = 0.0

        var before12s = DSPFrameOutput(
            dominantFrequencyHz: 0, rawSubBassRMS: 0, transientAmount: 0,
            limitedAmplitude: 0, thermalGain: 1, isThermalThrottling: false,
            shouldActuate: false, recommendedPacketDurationMs: 13
        )
        let hops10s = Int((10.0 / processor.hopDurationSeconds).rounded())
        for _ in 0..<hops10s {
            let hop = generateSine(frequencyHz: 45.0, amplitude: 0.95, frameCount: processor.hopSize, phase: &phase)
            before12s = processor.processFrame(hop)
        }
        XCTAssertFalse(before12s.isThermalThrottling)
        XCTAssertEqual(before12s.thermalGain, 1.0, accuracy: 1e-5)
        XCTAssertGreaterThan(before12s.limitedAmplitude, 0.85)

        var after16s = before12s
        let hops6s = Int((6.0 / processor.hopDurationSeconds).rounded())
        for _ in 0..<hops6s {
            let hop = generateSine(frequencyHz: 45.0, amplitude: 0.95, frameCount: processor.hopSize, phase: &phase)
            after16s = processor.processFrame(hop)
        }
        XCTAssertTrue(after16s.isThermalThrottling)
        XCTAssertLessThan(after16s.thermalGain, 0.95)
        XCTAssertGreaterThanOrEqual(after16s.thermalGain, 0.65)
    }

    func testRingBufferWrapAround() {
        let rb = LockFreeRingBuffer(minimumCapacity: 2048)
        let chunk = 500
        var expectedValue: Float = 0

        for round in 0..<12 {
            var input = [Float](repeating: 0, count: chunk)
            for i in 0..<chunk {
                input[i] = Float(round * chunk + i)
            }
            let written = input.withUnsafeBufferPointer { rb.write(from: $0.baseAddress!, count: chunk) }
            XCTAssertEqual(written, chunk)

            var output = [Float](repeating: -1, count: chunk)
            let read = output.withUnsafeMutableBufferPointer { rb.read(into: $0.baseAddress!, count: chunk) }
            XCTAssertEqual(read, chunk)

            for i in 0..<chunk {
                XCTAssertEqual(output[i], expectedValue)
                expectedValue += 1
            }
        }
    }
}
