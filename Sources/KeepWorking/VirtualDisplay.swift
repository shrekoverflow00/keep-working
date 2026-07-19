// Virtual Display — vendored from usb-display-mode TBDisplayCore
// (mac-app/TBDisplayCore/Sources/TBDisplayCore/Display/VirtualDisplay.swift)
// Create virtual displays using CGVirtualDisplay (private API)
//
// This uses private CoreGraphics APIs that Apple uses for Sidecar,
// AirPlay, and Mac Virtual Display. Works on Apple Silicon Macs.
//
// macOS-only: iOS/tvOS devices ARE the display, they don't create virtual ones

#if os(macOS)
import Foundation
import CoreGraphics

// MARK: - CGVirtualDisplay Private API Declarations

// These are private APIs but are stable across macOS versions on Apple Silicon
@objc private protocol CGVirtualDisplayDescriptorProtocol {
    init()
    var queue: DispatchQueue? { get set }
    var name: String? { get set }
    var maxPixelsWide: Int { get set }
    var maxPixelsHigh: Int { get set }
    var sizeInMillimeters: CGSize { get set }
    var productID: Int { get set }
    var vendorID: Int { get set }
    var serialNum: Int { get set }
}

@objc private protocol CGVirtualDisplaySettingsProtocol {
    init()
    var hiDPI: Bool { get set }
}

@objc private protocol CGVirtualDisplayModeProtocol {
    init()
    var width: Int { get set }
    var height: Int { get set }
    var refreshRate: Double { get set }
}

@objc private protocol CGVirtualDisplayProtocol {
    init?(descriptor: AnyObject, settings: AnyObject?)
    var displayID: CGDirectDisplayID { get }
    func apply(settings: AnyObject?, modes: [AnyObject]?)
}

// MARK: - Virtual Display Manager

/// Creates and manages virtual displays for TB Display Mode
public class VirtualDisplayManager {
    public static let shared = VirtualDisplayManager()
    
    private var displays: [UInt32: VirtualDisplayHandle] = [:]
    private var apiAvailable: Bool = false
    
    private var descriptorClass: AnyClass?
    private var settingsClass: AnyClass?
    private var modeClass: AnyClass?
    private var displayClass: AnyClass?
    
    private init() {
        loadPrivateAPIs()
    }
    
    private func loadPrivateAPIs() {
        // Load private classes from CoreGraphics
        descriptorClass = NSClassFromString("CGVirtualDisplayDescriptor")
        settingsClass = NSClassFromString("CGVirtualDisplaySettings")
        modeClass = NSClassFromString("CGVirtualDisplayMode")
        displayClass = NSClassFromString("CGVirtualDisplay")
        
        apiAvailable = descriptorClass != nil && displayClass != nil
        
        if apiAvailable {
            print("CGVirtualDisplay API available")
        } else {
            print("CGVirtualDisplay API not available - virtual displays disabled")
        }
    }
    
    /// Check if virtual display creation is supported
    public var isSupported: Bool {
        apiAvailable
    }
    
    /// Create a virtual display
    /// - Parameters:
    ///   - id: Unique identifier for this display
    ///   - name: Display name
    ///   - width: Logical width in pixels (what macOS reports to apps)
    ///   - height: Logical height in pixels (what macOS reports to apps)
    ///   - refreshRate: Refresh rate in Hz
    ///   - hiDPI: Enable HiDPI mode (if true, physical pixels = 2x logical)
    /// - Returns: The CGDirectDisplayID of the created display, or nil on failure
    public func createDisplay(
        id: UInt32,
        name: String,
        width: Int,
        height: Int,
        refreshRate: Double = 60.0,
        hiDPI: Bool = true
    ) -> CGDirectDisplayID? {
        guard apiAvailable else {
            print("Virtual display API not available")
            return nil
        }
        
        guard let descriptorClass = descriptorClass,
              let settingsClass = settingsClass,
              let modeClass = modeClass,
              let displayClass = displayClass else {
            return nil
        }
        
        // Create descriptor
        guard let descriptor = (descriptorClass as! NSObject.Type).init() as? NSObject else {
            print("Failed to create descriptor")
            return nil
        }
        
        // Configure descriptor - use setDispatchQueue: instead of setValue for queue
        let setQueueSelector = NSSelectorFromString("setDispatchQueue:")
        if descriptor.responds(to: setQueueSelector) {
            descriptor.perform(setQueueSelector, with: DispatchQueue.main)
        } else {
            descriptor.setValue(DispatchQueue.main, forKey: "queue")
        }
        descriptor.setValue(name, forKey: "name")
        
        // maxPixelsWide/maxPixelsHigh should be physical pixels
        // If hiDPI, physical = 2x logical; otherwise physical = logical
        let physicalWidth = hiDPI ? width * 2 : width
        let physicalHeight = hiDPI ? height * 2 : height
        descriptor.setValue(physicalWidth, forKey: "maxPixelsWide")
        descriptor.setValue(physicalHeight, forKey: "maxPixelsHigh")
        
        // Physical size in mm (approximate based on 110 DPI for logical resolution)
        let widthMM = Double(width) / 110.0 * 25.4
        let heightMM = Double(height) / 110.0 * 25.4
        descriptor.setValue(CGSize(width: widthMM, height: heightMM), forKey: "sizeInMillimeters")
        
        // Vendor/Product IDs (use unique values)
        descriptor.setValue(0x1234, forKey: "vendorID")  // Custom vendor
        descriptor.setValue(Int(id), forKey: "productID")
        descriptor.setValue(Int(id), forKey: "serialNum")

        // Set terminationHandler for debugging - logs when display is actually terminated
        let displayId = id
        let terminationBlock: @convention(block) () -> Void = {
            print("CGVirtualDisplay terminationHandler called - display \(displayId) terminated by system")
        }
        let setTerminationSelector = NSSelectorFromString("setTerminationHandler:")
        if descriptor.responds(to: setTerminationSelector) {
            descriptor.perform(setTerminationSelector, with: terminationBlock)
        } else {
            descriptor.setValue(terminationBlock, forKey: "terminationHandler")
        }

        // Create mode using the proper initializer
        let modeInitSelector = NSSelectorFromString("initWithWidth:height:refreshRate:")
        guard let modeObj = (modeClass as! NSObject.Type).perform(
            NSSelectorFromString("alloc")
        )?.takeUnretainedValue() as? NSObject else {
            print("Failed to alloc CGVirtualDisplayMode")
            return nil
        }
        
        // Initialize mode with dimensions and refresh rate
        let modeTypedInit = unsafeBitCast(
            modeObj.method(for: modeInitSelector),
            to: (@convention(c) (AnyObject, Selector, Int, Int, Double) -> AnyObject?).self
        )
        guard let mode = modeTypedInit(modeObj, modeInitSelector, width, height, refreshRate) as? NSObject else {
            print("Failed to init CGVirtualDisplayMode")
            return nil
        }
        
        // Create settings and set modes on it
        guard let settings = (settingsClass as! NSObject.Type).init() as? NSObject else {
            print("Failed to create settings")
            return nil
        }
        settings.setValue(hiDPI, forKey: "hiDPI")
        settings.setValue([mode], forKey: "modes")  // Set modes on settings object
        
        // Create the virtual display
        let initSelector = NSSelectorFromString("initWithDescriptor:")
        guard displayClass.instancesRespond(to: initSelector) else {
            print("CGVirtualDisplay doesn't respond to initWithDescriptor:")
            return nil
        }
        
        guard let display = (displayClass as! NSObject.Type).perform(
            NSSelectorFromString("alloc")
        )?.takeUnretainedValue() as? NSObject else {
            print("Failed to alloc CGVirtualDisplay")
            return nil
        }
        
        // Initialize with descriptor
        // IMPORTANT: Use takeRetainedValue() because init methods return +1 retained objects
        // Using takeUnretainedValue() would leak the object (extra retain never released)
        let initMethod = NSSelectorFromString("initWithDescriptor:")
        guard let initialized = display.perform(initMethod, with: descriptor)?.takeRetainedValue() as? NSObject else {
            print("Failed to init CGVirtualDisplay")
            return nil
        }
        
        // Apply settings (modes + hiDPI are on the settings object)
        // Use typed call since applySettings: returns BOOL
        let applySelector = NSSelectorFromString("applySettings:")
        if initialized.responds(to: applySelector) {
            let applyMethod = unsafeBitCast(
                initialized.method(for: applySelector),
                to: (@convention(c) (AnyObject, Selector, AnyObject) -> Bool).self
            )
            let success = applyMethod(initialized, applySelector, settings)
            if success {
                print("Virtual display settings applied (hiDPI: \(hiDPI), mode: \(width)x\(height)@\(Int(refreshRate))Hz)")
            } else {
                print("WARNING: applySettings returned false for virtual display \(name)")
            }
        } else {
            print("WARNING: CGVirtualDisplay doesn't respond to applySettings:")
        }
        
        // Get the display ID
        guard let displayIDValue = initialized.value(forKey: "displayID") as? UInt32 else {
            print("Failed to get displayID")
            return nil
        }
        
        let handle = VirtualDisplayHandle(
            id: id,
            displayID: displayIDValue,
            display: initialized,
            width: width,
            height: height,
            refreshRate: refreshRate
        )

        displays[id] = handle

        if hiDPI {
            print("Created virtual display \(name): \(width)x\(height) logical, \(physicalWidth)x\(physicalHeight) physical @\(Int(refreshRate))Hz hiDPI (ID: \(displayIDValue))")
        } else {
            print("Created virtual display \(name): \(width)x\(height)@\(Int(refreshRate))Hz (ID: \(displayIDValue))")
        }

        // Diagnostic: verify display mode after creation
        if let mode = CGDisplayCopyDisplayMode(displayIDValue) {
            let actualScale = Double(mode.pixelWidth) / Double(mode.width)
            print("  Actual mode: \(mode.width)x\(mode.height) pts, \(mode.pixelWidth)x\(mode.pixelHeight) px, scale=\(actualScale)")
            if hiDPI && actualScale < 1.5 {
                print("  WARNING: Requested hiDPI but display is not 2x (scale=\(actualScale))")
            }
        }

        // Note: Do NOT configure display here - let the system register it first
        // Caller should wait (e.g., Task.sleep) before starting screen capture
        // TestMode has proven this works reliably without explicit configuration

        return displayIDValue
    }
    
    /// Configure a display as extended (not mirroring any other display)
    /// This prevents macOS from showing the "What do you want to show?" dialog
    private func configureAsExtendedDisplay(_ displayID: CGDirectDisplayID) {
        var config: CGDisplayConfigRef?

        let beginErr = CGBeginDisplayConfiguration(&config)
        guard beginErr == .success, let config = config else {
            print("Failed to begin display configuration: \(beginErr)")
            return
        }

        // Set mirror to kCGNullDirectDisplay (0) means "don't mirror anything" = extended mode
        let mirrorErr = CGConfigureDisplayMirrorOfDisplay(config, displayID, kCGNullDirectDisplay)
        guard mirrorErr == .success else {
            print("Failed to configure display mirror: \(mirrorErr)")
            CGCancelDisplayConfiguration(config)
            return
        }

        // Complete the configuration
        let completeErr = CGCompleteDisplayConfiguration(config, .permanently)
        if completeErr == .success {
            print("Configured display \(displayID) as extended display")
        } else {
            print("Failed to complete display configuration: \(completeErr)")
        }
    }

    /// Destroy a virtual display
    public func destroyDisplay(id: UInt32) {
        guard let handle = displays.removeValue(forKey: id) else {
            return
        }

        // Use autoreleasepool to ensure immediate deallocation
        autoreleasepool {
            let display = handle.display

            // Try explicit termination methods - CGVirtualDisplay may require this
            // before the object is released for the display to actually disappear
            let stopSelector = NSSelectorFromString("stop")
            let terminateSelector = NSSelectorFromString("terminate")
            let invalidateSelector = NSSelectorFromString("invalidate")

            if display.responds(to: stopSelector) {
                print("Calling stop on CGVirtualDisplay \(id)")
                display.perform(stopSelector)
            } else if display.responds(to: terminateSelector) {
                print("Calling terminate on CGVirtualDisplay \(id)")
                display.perform(terminateSelector)
            } else if display.responds(to: invalidateSelector) {
                print("Calling invalidate on CGVirtualDisplay \(id)")
                display.perform(invalidateSelector)
            }

            print("Destroyed virtual display \(id) (displayID: \(handle.displayID))")
        }
        // handle goes out of scope here and should be deallocated
    }
    
    /// Get display ID for a virtual display
    public func getDisplayID(for id: UInt32) -> CGDirectDisplayID? {
        displays[id]?.displayID
    }
    
    /// Destroy all virtual displays
    public func destroyAll() {
        for id in displays.keys {
            destroyDisplay(id: id)
        }
    }
}

/// Handle to a created virtual display
private class VirtualDisplayHandle {
    let id: UInt32
    let displayID: CGDirectDisplayID
    let display: NSObject  // Retain the CGVirtualDisplay
    let width: Int
    let height: Int
    let refreshRate: Double
    
    init(id: UInt32, displayID: CGDirectDisplayID, display: NSObject, width: Int, height: Int, refreshRate: Double) {
        self.id = id
        self.displayID = displayID
        self.display = display
        self.width = width
        self.height = height
        self.refreshRate = refreshRate
    }
}

#endif // os(macOS)
