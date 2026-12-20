//
//  CPU.swift
//  StNesEmu
//
//  Created by paraches on 2018/11/09.
//  Copyright © 2018年 paraches lifestyle lab. All rights reserved.
//

import Foundation

class CPU: NSObject, Read, Write {
    enum AddressingMode: String {
        case accumulator = "accumulator"
        case implied = "implied"
        case immediate = "immediate"
        case relative = "relative"
        case zeroPage = "zeroPage"
        case zeroPageX = "zeroPageX"
        case zeroPageY = "zeroPageY"
        case absolute = "absolute"
        case absoluteX = "absoluteX"
        case absoluteY = "absoluteY"
        case preIndexedIndirect = "preIndexedIndirect"
        case postIndexedIndirect = "postIndexedIndirect"
        case indirectAbsolute = "indirectAbsolute"
    }
    
    struct F {
        static let CARRY = 0
        static let ZERO = 1
        static let INTERRUPT = 2
        static let DECIMAL = 3
        static let BREAK = 4
        static let RESERVED = 5
        static let OVERFLOW = 6
        static let NEGATIVE = 7
    }
    
    var PC: Word = 0x0000
    var SP: Byte = 0xFD
    var A: Byte = 0x00
    var X: Byte = 0x00
    var Y: Byte = 0x00
    var P: Byte = 0x24
    
    var hasBranched: Bool = false
    
    var bus: CPU_BUS
    var interrupts: Interrupts

    // Decoded opcode properties, cached after first use. Looking up a
    // [String: Any] dictionary and casting on every instruction was a
    // large part of the per-frame cost.
    private var opcodeProps: [(String, AddressingMode, Int)?] =
        [(String, AddressingMode, Int)?](repeating: nil, count: 256)
    private var opcodeKnown: [Bool] = [Bool](repeating: false, count: 256)
    
    init(bus: CPU_BUS, interrupts: Interrupts) {
        self.bus = bus
        self.interrupts = interrupts
        
        super.init()
    }

    //
    //  Read, Write to CPU_BUS
    //
    func read(_ address: Address) -> Byte {
        return bus.read(address)
    }
    
    func read(_ address: Address) -> Word {
        return bus.read(address)
    }
    
    func write(_ address: Address, _ data: Byte) {
        bus.write(address, data)
    }
    
    func write(_ address: Address, _ data: Word) {
        bus.write(address, data)
    }

    func indexYRead(_ address: Address) -> Address {
        let low: Byte  = read(address)
        let high: Byte = read((address & 0xFF00) | Word(Byte(address & 0xFF) &+ 1))
        
        return Address(page: high, offset: low)
        
    }

    //
    //  Fetch code from memory
    //
    func fetch(_ address: Address) -> Byte {
        PC = PC &+ 1
        return read(address)
    }
    
    func fetchWord(_ address: Address) -> Word {
        PC = PC &+ 2
        return read(address)
    }
    
    //
    //  Stack
    //
    func push(_ data: Byte) {
        write(0x0100 | Address(SP), data)
        SP = SP &- 1
    }
    
    func pop() -> Byte {
        SP = SP &+ 1
        return read(0x0100 | Address(SP))
    }
    
    func pushStatus() {
        push(P)
    }
    
    func popStatus() {
        P = pop()
    }
    
    func pushPC() {
        push(PC.page)
        push(PC.offset)
    }
    func popPC() {
        let lpc = pop()
        let hpc = pop()
        PC = Address(page: hpc, offset: lpc)
    }
    
    //
    //  Jump
    //
    func branch(_ address: Address) {
        PC = address
        hasBranched = true
    }
    
    //
    //  Interrupts
    //
    func processNMI() {
        interrupts.deassertNMI()
        P[F.BREAK] = false
        pushPC()
        pushStatus()
        P[F.INTERRUPT] = true
        PC = read(0xFFFA)
    }
    
    func processIRQ() {
        if P[F.INTERRUPT] { return }
        
        interrupts.deassertIRQ()
        P[F.BREAK] = false
        pushPC()
        pushStatus()
        P[F.INTERRUPT] = true
        PC = read(0xFFFE)
    }
    
    //
    //  Reset
    //
    func resetRegisters() {
        SP = 0xFD
        A = 0x00
        X = 0x00
        Y = 0x00
        P = 0x24        //  Reserved, Interrupt
    }
    
    func reset() {
        resetRegisters()
        PC = read(0xFFFC)
    }
    
    //
    //  Step
    //
    @discardableResult
    func run(_ debug: Bool=false) -> Int {
        // Interrupt entry takes 7 cycles on hardware; not counting it gave
        // the CPU free time every frame.
        var interruptCycle = 0
        if interrupts.isNMIAssert() {
            processNMI()
            interruptCycle += 7
        }

        if interrupts.isIRQAssert() && !P[F.INTERRUPT] {
            processIRQ()
            interruptCycle += 7
        }

        let pc = PC
        let code: Byte = fetch(PC)
        if !opcodeKnown[Int(code)] {
            opcodeKnown[Int(code)] = true
            if let opcode = OpCode.opcodeTable[code] {
                opcodeProps[Int(code)] = getOpcodeProp(opcode)
            }
        }
        if let (baseName, mode, cycle) = opcodeProps[Int(code)] {
            let (addrOrData, additionalCycle) = getAddrOrDataWithAdditionalCycle(mode)
            if debug {
                storeStepInfo(opcode: code, mode: mode, pc: pc)
            }
            execInstruction(baseName, addrOrData, mode)
            // Page-cross extra cycles apply to loads only. Stores and
            // read-modify-write instructions already include them in their
            // base cycle count, and (indirect,X) never has one. Charging
            // them anyway inflated the CPU time per frame.
            var extra = additionalCycle
            switch mode {
            case .preIndexedIndirect:
                extra = 0
            case .absoluteX, .absoluteY, .postIndexedIndirect:
                let fixedCycle: Set<String> = ["STA", "STX", "STY", "ASL", "LSR",
                                               "ROL", "ROR", "INC", "DEC", "DCP",
                                               "ISB", "SLO", "RLA", "SRE", "RRA"]
                if fixedCycle.contains(baseName) { extra = 0 }
            default:
                break
            }
            return cycle + extra + (hasBranched ? 1 : 0) + interruptCycle
        }

        return 1 + interruptCycle
    }
    
    func getOpcodeProp(_ opcode: Dictionary<String, Any>) -> (String, AddressingMode, Int)? {
        if let modeName = opcode["mode"] as? String,
            let mode = AddressingMode(rawValue: modeName),
            let baseName = opcode["baseName"] as? String,
            let cycle = opcode["cycle"] as? Int {
            return (baseName, mode, cycle)
        }
        return nil
    }
}
