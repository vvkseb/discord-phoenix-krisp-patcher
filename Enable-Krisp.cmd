<# :
@echo off
setlocal
set "PHOENIX_PATCHER_DIR=%~dp0"
echo(%*|findstr /i /c:"--no-pause" >nul && set "PHOENIX_NO_PAUSE=1"
echo(%*|findstr /i /c:"--help" >nul && set "PHOENIX_NO_PAUSE=1"
echo(%*|findstr /i /c:"/?" >nul && set "PHOENIX_NO_PAUSE=1"
set "PHOENIX_PS1=%PHOENIX_PATCHER_DIR%DiscordPhoenix-Krisp-Runner-%RANDOM%%RANDOM%.ps1"
copy /y "%~f0" "%PHOENIX_PS1%" >nul 2>&1
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%PHOENIX_PS1%" %*
set "PHOENIX_EXIT=%ERRORLEVEL%"
del /f /q "%PHOENIX_PS1%" >nul 2>&1
if not defined PHOENIX_NO_PAUSE pause >nul
exit /b %PHOENIX_EXIT%
#>
$ErrorActionPreference = 'Stop'

$dir = $env:PHOENIX_PATCHER_DIR
if ([string]::IsNullOrWhiteSpace($dir)) { $dir = $PSScriptRoot }
$dir = [System.IO.Path]::GetFullPath($dir)
if (-not $dir.EndsWith('\')) { $dir += '\' }

$forward = New-Object System.Collections.Generic.List[string]
$noLaunch = $false
foreach ($arg in $args) {
    if ($arg -ieq '--no-launch') { $noLaunch = $true; continue }
    if ($arg -ieq '--no-pause') { continue }
    if ($arg -ieq '--help' -or $arg -eq '/?') {
        Write-Host 'Usage: Enable-Krisp.cmd [--no-launch] [--no-pause] [Phoenix arguments...]'
        Write-Host ''
        Write-Host 'Place this script in an extracted Windows Discord Phoenix folder and run it.'
        Write-Host 'It patches the local Krisp host checks, saves backups, and starts Phoenix with a writable profile.'
        exit 0
    }
    $forward.Add($arg)
}

Write-Host ''
Write-Host 'Discord Phoenix - Krisp enabler'
Write-Host ('App folder: ' + $dir)
Write-Host ''

$cs = @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Text;

namespace PhoenixKrisp
{
    public enum SiteState
    {
        Missing,
        AlreadyPatched,
        Patched
    }

    public sealed class FileResult
    {
        public string FileName;
        public bool IsKrispTarget;
        public SiteState StartStatus;
        public SiteState VerifyStatus;
        public bool Changed;
        public string Error;

        public bool Success
        {
            get
            {
                return IsKrispTarget && Error == null &&
                    (StartStatus != SiteState.Missing || VerifyStatus != SiteState.Missing);
            }
        }
    }

    internal struct CodeRange
    {
        public long Start;
        public long End;
    }

    internal sealed class Section
    {
        public string Name;
        public uint Rva;
        public int RawOffset;
        public int Size;
        public uint Characteristics;
        public bool Executable { get { return (Characteristics & 0x20000000U) != 0; } }
    }

    internal sealed class PeImage
    {
        public const uint MachineX64 = 0x8664;
        public const uint MachineArm64 = 0xaa64;

        public byte[] Data;
        public uint Machine;
        public long ImageBase;
        public List<Section> Sections = new List<Section>();
        public Section Code;
        public uint ExceptionRva;
        public uint ExceptionSize;
        private int exceptionOffset;

        public static PeImage Parse(byte[] data)
        {
            if (data.Length < 0x100 || data[0] != 0x4d || data[1] != 0x5a) return null;
            int pe = BitConverter.ToInt32(data, 0x3c);
            if (pe < 0 || pe > data.Length - 24) return null;
            if (data[pe] != 0x50 || data[pe + 1] != 0x45 || data[pe + 2] != 0 || data[pe + 3] != 0) return null;
            uint machine = BitConverter.ToUInt16(data, pe + 4);
            if (machine != MachineX64 && machine != MachineArm64) return null;
            int optional = pe + 24;
            if (optional > data.Length - 240 || BitConverter.ToUInt16(data, optional) != 0x20b) return null;

            PeImage image = new PeImage();
            image.Data = data;
            image.Machine = machine;
            image.ImageBase = BitConverter.ToInt64(data, optional + 24);
            int count = BitConverter.ToUInt16(data, pe + 6);
            int optionalSize = BitConverter.ToUInt16(data, pe + 20);
            int table = optional + optionalSize;
            if (count <= 0 || table < optional + 112 || table > data.Length - count * 40) return null;
            for (int i = 0; i < count; i++)
            {
                int entry = table + i * 40;
                int nameEnd = entry;
                while (nameEnd < entry + 8 && data[nameEnd] != 0) nameEnd++;
                string name = Encoding.ASCII.GetString(data, entry, nameEnd - entry);
                uint virtualSize = BitConverter.ToUInt32(data, entry + 8);
                uint rva = BitConverter.ToUInt32(data, entry + 12);
                uint rawSize = BitConverter.ToUInt32(data, entry + 16);
                uint rawPointer = BitConverter.ToUInt32(data, entry + 20);
                uint characteristics = BitConverter.ToUInt32(data, entry + 36);
                long size = Math.Min((long)virtualSize, (long)rawSize);
                if (size < 0 || rawPointer > (uint)data.Length || size > data.Length - (long)rawPointer) return null;
                Section section = new Section();
                section.Name = name;
                section.Rva = rva;
                section.RawOffset = (int)rawPointer;
                section.Size = (int)size;
                section.Characteristics = characteristics;
                image.Sections.Add(section);
                if (name == ".text" && section.Executable && section.Size > 0) image.Code = section;
            }
            if (image.Code == null) return null;
            image.ExceptionRva = BitConverter.ToUInt32(data, optional + 112 + 3 * 8);
            image.ExceptionSize = BitConverter.ToUInt32(data, optional + 112 + 3 * 8 + 4);
            image.exceptionOffset = image.RvaToOffset(image.ExceptionRva);
            if (image.ExceptionRva != 0 && (image.ExceptionSize == 0 || image.exceptionOffset == 0)) image.exceptionOffset = 0;
            return image;
        }

        public int RvaToOffset(uint rva)
        {
            for (int i = 0; i < Sections.Count; i++)
            {
                Section s = Sections[i];
                if (rva >= s.Rva && rva < s.Rva + (uint)s.Size)
                {
                    long offset = (long)s.RawOffset + (rva - s.Rva);
                    if (offset >= 0 && offset < Data.Length) return (int)offset;
                }
            }
            return 0;
        }

        public uint ReadRvaU32(uint rva)
        {
            int offset = RvaToOffset(rva);
            if (offset == 0 || offset > Data.Length - 4) throw new InvalidDataException("Invalid PE data reference.");
            return BitConverter.ToUInt32(Data, offset);
        }

        private int Arm64FunctionLength(uint unwind)
        {
            uint flag = unwind & 3;
            if (flag == 1) return (int)(((unwind >> 2) & 0x7ff) * 4);
            if (flag != 0) throw new InvalidDataException("Unsupported ARM64 function fragment.");
            if ((unwind & 3) != 0) throw new InvalidDataException("Unsupported ARM64 unwind record.");
            uint header = ReadRvaU32(unwind);
            if (((header >> 18) & 3) != 0) throw new InvalidDataException("Unsupported ARM64 unwind version.");
            int epilogs = (int)((header >> 22) & 31);
            int codeWords = (int)(header >> 27);
            uint codesRva = unwind + 4;
            if (epilogs == 0 && codeWords == 0)
            {
                uint extended = ReadRvaU32(codesRva);
                epilogs = (int)(extended & 0xffff);
                codeWords = (int)((extended >> 16) & 0xff);
                codesRva += 4;
            }
            if ((header & (1U << 21)) == 0) codesRva += (uint)(epilogs * 4);
            int offset = RvaToOffset(codesRva);
            if (offset == 0 || offset > Data.Length - codeWords * 4) throw new InvalidDataException("Invalid ARM64 unwind codes.");
            int end = offset + codeWords * 4;
            while (offset < end)
            {
                byte opcode = Data[offset];
                if (opcode == 0xe4) return (int)((header & 0x3ffff) * 4);
                if (opcode == 0xe5) throw new InvalidDataException("Unsupported ARM64 function fragment.");
                int size;
                if (opcode == 0xe0) size = 4;
                else if (opcode == 0xe7) size = 3;
                else if ((opcode >= 0xc0 && opcode <= 0xdf) || opcode == 0xe2) size = 2;
                else if (opcode <= 0xec || opcode == 0xfc) size = 1;
                else throw new InvalidDataException("Unsupported ARM64 unwind opcode.");
                offset += size;
            }
            throw new InvalidDataException("Unterminated ARM64 unwind prologue.");
        }

        private void PrimaryX64(ref uint begin, ref uint end, uint unwind)
        {
            HashSet<uint> visited = new HashSet<uint>();
            while (visited.Add(unwind))
            {
                int offset = RvaToOffset(unwind);
                if (offset == 0 || offset > Data.Length - 4) throw new InvalidDataException("Invalid x64 unwind data.");
                byte version = Data[offset];
                if ((version >> 3) != 4) return;
                byte count = Data[offset + 2];
                int chainedOffset = offset + 4 + ((count + 1) & ~1) * 2;
                if (chainedOffset > Data.Length - 12) throw new InvalidDataException("Truncated x64 chained unwind data.");
                begin = BitConverter.ToUInt32(Data, chainedOffset);
                end = BitConverter.ToUInt32(Data, chainedOffset + 4);
                unwind = BitConverter.ToUInt32(Data, chainedOffset + 8);
            }
            throw new InvalidDataException("Cyclic x64 unwind chain.");
        }

        public CodeRange LookupFunction(long referenceStart, long referenceEnd, int patchSize)
        {
            if (exceptionOffset == 0 || ExceptionSize < 8) throw new InvalidDataException("No PE function table.");
            int entrySize = Machine == MachineArm64 ? 8 : 12;
            int count = (int)(ExceptionSize / (uint)entrySize);
            long rva = referenceStart - ImageBase;
            int low = 0, high = count;
            while (low < high)
            {
                int middle = (low + high) / 2;
                uint begin = BitConverter.ToUInt32(Data, exceptionOffset + middle * entrySize);
                if (begin <= rva) low = middle + 1;
                else high = middle;
            }
            int index = low - 1;
            if (index < 0) throw new InvalidDataException("No function boundary for reference.");
            int entry = exceptionOffset + index * entrySize;
            uint fnBegin = BitConverter.ToUInt32(Data, entry);
            uint fnEnd;
            if (Machine == MachineArm64)
            {
                uint unwind = BitConverter.ToUInt32(Data, entry + 4);
                fnEnd = fnBegin + (uint)Arm64FunctionLength(unwind);
            }
            else
            {
                fnEnd = BitConverter.ToUInt32(Data, entry + 4);
                if (referenceEnd - ImageBase > fnEnd) throw new InvalidDataException("No function boundary for reference.");
                uint unwind = BitConverter.ToUInt32(Data, entry + 8);
                PrimaryX64(ref fnBegin, ref fnEnd, unwind);
            }
            long codeEnd = (long)Code.Rva + Code.Size;
            if (referenceEnd - ImageBase > fnEnd) throw new InvalidDataException("No function boundary for reference.");
            if (fnBegin < Code.Rva || fnEnd > codeEnd || fnBegin + (long)patchSize > fnEnd)
                throw new InvalidDataException("Reference is outside a patchable function.");
            CodeRange range;
            range.Start = ImageBase + fnBegin;
            range.End = ImageBase + fnEnd;
            return range;
        }
    }

    internal sealed class X64Match
    {
        public int ImmediateOffset;
        public int BranchOffset;
        public byte[] BranchBytes;
        public bool Patched;
    }

    internal sealed class Arm64Match
    {
        public int ImmediateOffset;
        public int BranchOffset;
        public uint ImmediateWord;
        public uint BranchWord;
        public bool Patched;
    }

    public static class Patcher
    {
        private static readonly string[] HostMarkers = new string[]
        {
            "krisp-host-check",
            "krisp::host_check",
            "krisp: host not verified as signed by Discord"
        };
        private static readonly string WinSignatureError = "no valid Authenticode signature (WinVerifyTrust ";

        private static readonly byte[] WinX64Signed = new byte[]
        {
            0x48, 0xc7, 0x01, 0x02, 0x00, 0x00, 0x00, 0x31, 0xc0, 0x48, 0x89, 0x41, 0x08, 0x48, 0x89, 0x41, 0x10, 0x48,
            0x89, 0x41, 0x18, 0x48, 0x89, 0xc8, 0xc3
        };
        private static readonly byte[] Arm64Signed = new byte[]
        {
            0x49, 0x00, 0x80, 0xd2, 0x09, 0x7d, 0x00, 0xa9, 0x1f, 0x7d, 0x01, 0xa9, 0xc0, 0x03, 0x5f, 0xd6
        };

        private static uint U32(byte[] data, int offset)
        {
            return BitConverter.ToUInt32(data, offset);
        }

        private static bool Matches(byte[] bytes, int offset, params byte[] expected)
        {
            if (offset < 0 || offset + expected.Length > bytes.Length) return false;
            for (int i = 0; i < expected.Length; i++) if (bytes[offset + i] != expected[i]) return false;
            return true;
        }

        private static List<int> FindOccurrences(byte[] data, int start, int length, byte[] needle)
        {
            List<int> found = new List<int>();
            if (needle.Length == 0 || length < needle.Length) return found;
            int end = start + length - needle.Length;
            byte first = needle[0];
            int offset = start;
            while (offset <= end)
            {
                int next = Array.IndexOf(data, first, offset, end - offset + 1);
                if (next < 0) break;
                bool ok = true;
                for (int i = 1; i < needle.Length; i++)
                {
                    if (data[next + i] != needle[i]) { ok = false; break; }
                }
                if (ok) found.Add(next - start);
                offset = next + 1;
            }
            return found;
        }

        private static HashSet<long> StringAddresses(PeImage pe, string value, int precedingBytes)
        {
            byte[] needle = Encoding.UTF8.GetBytes(value);
            HashSet<long> addresses = new HashSet<long>();
            foreach (Section section in pe.Sections)
            {
                if (section.Executable || section.Size == 0) continue;
                List<int> offsets = FindOccurrences(pe.Data, section.RawOffset, section.Size, needle);
                foreach (int offset in offsets)
                {
                    long address = pe.ImageBase + section.Rva + offset;
                    for (int i = 0; i <= precedingBytes; i++) addresses.Add(address - i);
                }
            }
            return addresses;
        }

        private static Dictionary<long, CodeRange> AddReferenceFunctions(PeImage pe, Dictionary<long, CodeRange> functions, long start, long end)
        {
            try
            {
                CodeRange range = pe.LookupFunction(start, end, 0);
                functions[range.Start] = range;
            }
            catch (InvalidDataException) { }
            return functions;
        }

        private static Dictionary<long, CodeRange> ReferencingFunctions(PeImage pe, HashSet<long> targets)
        {
            Dictionary<long, CodeRange> functions = new Dictionary<long, CodeRange>();
            if (targets.Count == 0) return functions;
            Section code = pe.Code;
            long codeAddress = pe.ImageBase + code.Rva;
            if (pe.Machine == PeImage.MachineX64)
            {
                for (int offset = 0; offset + 4 <= code.Size; offset++)
                {
                    int disp = BitConverter.ToInt32(pe.Data, code.RawOffset + offset);
                    long target = codeAddress + offset + 4 + (long)disp;
                    if (targets.Contains(target)) AddReferenceFunctions(pe, functions, codeAddress + offset, codeAddress + offset + 4);
                }
            }
            else
            {
                for (int offset = 0; offset + 8 <= code.Size; offset += 4)
                {
                    uint instruction = U32(pe.Data, code.RawOffset + offset);
                    if (((instruction & 0x9f000000U) >> 0) != 0x90000000U) continue;
                    long pc = codeAddress + offset;
                    long page = Arm64PcRelativeAddress(instruction, pc);
                    int register = (int)(instruction & 31);
                    int limit = Math.Min(offset + 16, code.Size - 4);
                    for (int next = offset + 4; next <= limit; next += 4)
                    {
                        uint partner = U32(pe.Data, code.RawOffset + next);
                        if (((partner >> 5) & 31) != register) continue;
                        long displacement = (partner >> 10) & 0xfff;
                        uint opcode = partner & 0xffc00000U;
                        long target = page + (opcode == 0xf9400000U ? displacement * 8 : displacement);
                        if ((opcode == 0x91000000U || opcode == 0xf9400000U) && targets.Contains(target))
                        {
                            AddReferenceFunctions(pe, functions, pc, codeAddress + next + 4);
                            break;
                        }
                    }
                }
            }
            return functions;
        }

        private static long Arm64PcRelativeAddress(uint instruction, long pc)
        {
            long raw = (((instruction >> 5) & 0x7ffffU) << 2) | ((instruction >> 29) & 3U);
            if ((raw & (1L << 20)) != 0) raw -= 1L << 21;
            long displacement = raw * 4096;
            return (instruction >> 31) != 0 ? (pc - (pc % 4096)) + displacement : pc + displacement;
        }

        private static void AddEmbeddedMarkerFunctions(PeImage pe, Dictionary<long, CodeRange> functions, string marker)
        {
            byte[] bytes = Encoding.UTF8.GetBytes(marker);
            Section code = pe.Code;
            long codeAddress = pe.ImageBase + code.Rva;
            for (int start = 0; start + 4 <= bytes.Length; start++)
            {
                byte[] chunk = new byte[4];
                Array.Copy(bytes, start, chunk, 0, 4);
                foreach (int offset in FindOccurrences(pe.Data, code.RawOffset, code.Size, chunk))
                {
                    AddReferenceFunctions(pe, functions, codeAddress + offset, codeAddress + offset + 4);
                }
            }
        }

        private static List<X64Match> FindStartX64(byte[] bytes, int start, int length)
        {
            List<X64Match> found = new List<X64Match>();
            int endOfSlice = start + length;
            for (int i = start; i + 4 <= endOfSlice;)
            {
                if (bytes[i] != 0xf0) { i++; continue; }
                int p = i + 1;
                int rex = 0;
                bool hasRex = false;
                if (p < endOfSlice && (bytes[p] & 0xf0) == 0x40) { rex = bytes[p]; hasRex = true; p++; }
                if (p + 3 > endOfSlice || bytes[p] != 0x0f || bytes[p + 1] != 0xb0) { i++; continue; }
                int modrm = bytes[p + 2];
                int mod = modrm >> 6;
                int reg = (modrm >> 3) & 7;
                int rm = modrm & 7;
                if (mod == 3) { i++; continue; }
                int end = p + 3;
                int sibBase = 0;
                if (rm == 4)
                {
                    if (end >= endOfSlice) break;
                    sibBase = bytes[end] & 7;
                    end++;
                }
                if (mod == 0) { if (rm == 5 || (rm == 4 && sibBase == 5)) end += 4; }
                else if (mod == 1) end += 1;
                else end += 4;
                if (end + 2 > endOfSlice) { i++; continue; }

                byte[] branchBytes;
                bool branchPatched;
                if (end + 6 <= endOfSlice && Matches(bytes, end, 0x0f, 0x85)) { branchBytes = new byte[] { 0x90, 0xe9 }; branchPatched = false; }
                else if (end + 6 <= endOfSlice && Matches(bytes, end, 0x90, 0xe9)) { branchBytes = new byte[] { 0x90, 0xe9 }; branchPatched = true; }
                else if (bytes[end] == 0x75) { branchBytes = new byte[] { 0xeb }; branchPatched = false; }
                else if (bytes[end] == 0xeb) { branchBytes = new byte[] { 0xeb }; branchPatched = true; }
                else { i++; continue; }

                int source = reg | ((rex & 4) != 0 ? 8 : 0);
                int assignedOffset = -1;
                int assignedValue = 0;
                for (int j = Math.Max(0, i - 24); j < i;)
                {
                    int immOffset = -1, value = 0, insLength = 0;
                    if (source < 4)
                    {
                        if (j + 2 <= i && bytes[j] == 0xb0 + source) { immOffset = j + 1; value = bytes[j + 1]; insLength = 2; }
                        else if (j + 3 <= i && bytes[j] == 0x40 && bytes[j + 1] == 0xb0 + source) { immOffset = j + 2; value = bytes[j + 2]; insLength = 3; }
                        else if (j + 5 <= i && Matches(bytes, j, (byte)(0xb8 + source)) && Matches(bytes, j + 2, 0, 0, 0)) { immOffset = j + 1; value = bytes[j + 1]; insLength = 5; }
                    }
                    else if (source < 8)
                    {
                        if (hasRex)
                        {
                            if (j + 3 <= i && bytes[j] == 0x40 && bytes[j + 1] == 0xb0 + source) { immOffset = j + 2; value = bytes[j + 2]; insLength = 3; }
                            else if (j + 5 <= i && Matches(bytes, j, (byte)(0xb8 + source)) && Matches(bytes, j + 2, 0, 0, 0)) { immOffset = j + 1; value = bytes[j + 1]; insLength = 5; }
                        }
                        else if (j + 2 <= i && bytes[j] == 0xb0 + source) { immOffset = j + 1; value = bytes[j + 1]; insLength = 2; }
                    }
                    else
                    {
                        int low = source - 8;
                        if (j + 3 <= i && bytes[j] == 0x41 && bytes[j + 1] == 0xb0 + low) { immOffset = j + 2; value = bytes[j + 2]; insLength = 3; }
                        else if (j + 6 <= i && bytes[j] == 0x41 && Matches(bytes, j + 1, (byte)(0xb8 + low)) && Matches(bytes, j + 3, 0, 0, 0)) { immOffset = j + 2; value = bytes[j + 2]; insLength = 6; }
                    }
                    if (immOffset >= 0 && (value == 1 || value == 2))
                    {
                        assignedOffset = immOffset;
                        assignedValue = value;
                        j += insLength;
                    }
                    else j++;
                }
                if (assignedOffset >= 0 && (assignedValue == 2) == branchPatched)
                {
                    X64Match match = new X64Match();
                    match.ImmediateOffset = assignedOffset - start;
                    match.BranchOffset = end - start;
                    match.BranchBytes = branchBytes;
                    match.Patched = branchPatched;
                    found.Add(match);
                }
                i = end;
            }
            return found;
        }

        private static List<Arm64Match> FindStartArm64(byte[] bytes, int start, int length)
        {
            List<Arm64Match> found = new List<Arm64Match>();
            int endOfSlice = start + length;
            for (int i = start; i + 8 <= endOfSlice; i += 4)
            {
                uint cas = U32(bytes, i);
                if ((cas & 0xffa07c00U) != 0x08a07c00U) continue;
                int rs = (int)((cas >> 16) & 31);
                int rt = (int)(cas & 31);
                uint next = U32(bytes, i + 4);
                uint branchWord;
                bool branchPatched;
                if ((next & 0xff00001fU) == (0x35000000U | (uint)rs))
                {
                    int raw19 = (int)((next >> 5) & 0x7ffffU);
                    int imm19 = (raw19 << 13) >> 13;
                    branchWord = (uint)(0x14000000 | (imm19 & 0x03ffffff));
                    branchPatched = false;
                }
                else if ((next & 0xfc000000U) == 0x14000000U) { branchWord = next; branchPatched = true; }
                else continue;

                int assignedOffset = -1, assignedValue = 0;
                uint assignedWord = 0;
                for (int j = Math.Max(start, i - 32); j < i; j += 4)
                {
                    uint previous = U32(bytes, j);
                    int value = 0;
                    if (previous == (0x52800020U | (uint)rt) || previous == (0xd2800020U | (uint)rt)) value = 1;
                    else if (previous == (0x52800040U | (uint)rt) || previous == (0xd2800040U | (uint)rt)) value = 2;
                    if (value != 0)
                    {
                        assignedOffset = j - start;
                        assignedValue = value;
                        assignedWord = value == 2 ? previous : (previous & ~0x60U) | 0x40U;
                    }
                }
                if (assignedOffset >= 0 && (assignedValue == 2) == branchPatched)
                {
                    Arm64Match match = new Arm64Match();
                    match.ImmediateOffset = assignedOffset;
                    match.BranchOffset = i + 4 - start;
                    match.ImmediateWord = assignedWord;
                    match.BranchWord = branchWord;
                    match.Patched = branchPatched;
                    found.Add(match);
                }
            }

            for (int i = start; i + 12 <= endOfSlice; i += 4)
            {
                uint mov = U32(bytes, i);
                if (mov != 0x52800021U && mov != 0x52800041U) continue;
                int call = -1;
                for (int j = i + 4; j <= i + 4 * 8 && j + 4 <= endOfSlice; j += 4)
                {
                    if ((U32(bytes, j) & 0xfc000000U) == 0x94000000U) { call = j; break; }
                }
                if (call < 0) continue;
                int compare = -1;
                for (int j = call + 4; j <= call + 4 * 6 && j + 8 <= endOfSlice; j += 4)
                {
                    if (U32(bytes, j) == 0x7100001fU) { compare = j; break; }
                }
                if (compare < 0) continue;
                uint branch = U32(bytes, compare + 4);
                int immediateValue = mov == 0x52800021U ? 1 : 2;
                uint branchWord;
                bool branchPatched;
                if ((branch & 0xff00001fU) == 0x54000001U)
                {
                    int raw19 = (int)((branch >> 5) & 0x7ffffU);
                    int imm19 = (raw19 << 13) >> 13;
                    branchWord = (uint)(0x14000000 | (imm19 & 0x03ffffff));
                    branchPatched = false;
                }
                else if ((branch & 0xfc000000U) == 0x14000000U) { branchWord = branch; branchPatched = true; }
                else continue;
                if ((immediateValue == 2) == branchPatched)
                {
                    Arm64Match match = new Arm64Match();
                    match.ImmediateOffset = i - start;
                    match.BranchOffset = compare + 4 - start;
                    match.ImmediateWord = immediateValue == 2 ? mov : mov + 0x20U;
                    match.BranchWord = branchWord;
                    match.Patched = branchPatched;
                    found.Add(match);
                }
            }
            return found;
        }

        private static bool SetByte(byte[] data, int offset, byte value)
        {
            if (data[offset] == value) return false;
            data[offset] = value;
            return true;
        }

        private static bool SetBytes(byte[] data, int offset, byte[] value)
        {
            bool changed = false;
            for (int i = 0; i < value.Length; i++) changed |= SetByte(data, offset + i, value[i]);
            return changed;
        }

        private static bool SetU32(byte[] data, int offset, uint value)
        {
            byte[] bytes = BitConverter.GetBytes(value);
            return SetBytes(data, offset, bytes);
        }

        private static SiteState PatchStartHostCheck(PeImage pe)
        {
            HashSet<long> targets = StringAddresses(pe, "krisp-host-check", 16);
            Dictionary<long, CodeRange> functions = ReferencingFunctions(pe, targets);
            AddEmbeddedMarkerFunctions(pe, functions, "krisp-host-check");
            int textOffset = pe.Code.RawOffset;
            List<KeyValuePair<int, object>> candidates = new List<KeyValuePair<int, object>>();
            foreach (CodeRange fn in functions.Values)
            {
                int baseOffset = (int)(fn.Start - pe.ImageBase - pe.Code.Rva);
                if (baseOffset < 0 || fn.End > pe.ImageBase + pe.Code.Rva + pe.Code.Size) continue;
                int length = (int)Math.Min(fn.End - fn.Start, 0x90);
                List<X64Match> x64 = pe.Machine == PeImage.MachineX64 ? FindStartX64(pe.Data, textOffset + baseOffset, length) : null;
                List<Arm64Match> arm = pe.Machine == PeImage.MachineArm64 ? FindStartArm64(pe.Data, textOffset + baseOffset, length) : null;
                if (x64 != null && x64.Count == 1) candidates.Add(new KeyValuePair<int, object>(baseOffset, x64[0]));
                if (arm != null && arm.Count == 1) candidates.Add(new KeyValuePair<int, object>(baseOffset, arm[0]));
            }
            if (candidates.Count != 1)
            {
                if (candidates.Count == 0)
                    throw new InvalidDataException(functions.Count > 0 ? "Krisp host-status transition has an unsupported shape." : "No code references the Krisp host check marker.");
                throw new InvalidDataException("Found multiple possible Krisp host-status transitions.");
            }
            int basePosition = textOffset + candidates[0].Key;
            if (pe.Machine == PeImage.MachineX64)
            {
                X64Match m = (X64Match)candidates[0].Value;
                bool changed = false;
                changed |= SetByte(pe.Data, basePosition + m.ImmediateOffset, 2);
                changed |= SetBytes(pe.Data, basePosition + m.BranchOffset, m.BranchBytes);
                return changed ? SiteState.Patched : SiteState.AlreadyPatched;
            }
            else
            {
                Arm64Match m = (Arm64Match)candidates[0].Value;
                bool changed = false;
                changed |= SetU32(pe.Data, basePosition + m.ImmediateOffset, m.ImmediateWord);
                changed |= SetU32(pe.Data, basePosition + m.BranchOffset, m.BranchWord);
                return changed ? SiteState.Patched : SiteState.AlreadyPatched;
            }
        }

        private static SiteState PatchVerifyHostSignature(PeImage pe)
        {
            HashSet<long> targets = StringAddresses(pe, WinSignatureError, 1);
            if (targets.Count == 0) throw new InvalidDataException("Krisp signature error message is missing.");
            byte[] stub = pe.Machine == PeImage.MachineX64 ? WinX64Signed : Arm64Signed;
            List<CodeRange> candidates = new List<CodeRange>();
            foreach (CodeRange fn in ReferencingFunctions(pe, targets).Values)
            {
                if (fn.End - fn.Start >= stub.Length) candidates.Add(fn);
            }
            if (candidates.Count != 1)
            {
                if (candidates.Count == 0) throw new InvalidDataException("No function references the Krisp signature error message.");
                throw new InvalidDataException("Multiple functions reference the Krisp signature error message.");
            }
            int rawOffset = pe.Code.RawOffset + (int)(candidates[0].Start - pe.ImageBase - pe.Code.Rva);
            bool changed = SetBytes(pe.Data, rawOffset, stub);
            return changed ? SiteState.Patched : SiteState.AlreadyPatched;
        }

        public static FileResult PatchFile(string path)
        {
            FileResult result = new FileResult();
            result.FileName = Path.GetFileName(path);
            result.StartStatus = SiteState.Missing;
            result.VerifyStatus = SiteState.Missing;
            byte[] data = File.ReadAllBytes(path);
            PeImage pe = PeImage.Parse(data);
            if (pe == null) return result;
            bool hasMarker = false;
            foreach (string marker in HostMarkers)
            {
                if (StringAddresses(pe, marker, 0).Count > 0) { hasMarker = true; break; }
            }
            if (!hasMarker) return result;
            result.IsKrispTarget = true;
            List<string> errors = new List<string>();
            try { result.StartStatus = PatchStartHostCheck(pe); }
            catch (Exception ex) { errors.Add("host-status override: " + ex.Message); }
            try { result.VerifyStatus = PatchVerifyHostSignature(pe); }
            catch (Exception ex) { errors.Add("signature-check bypass: " + ex.Message); }
            if (result.StartStatus == SiteState.Missing && result.VerifyStatus == SiteState.Missing)
            {
                result.Error = string.Join("; ", errors.ToArray());
                return result;
            }
            result.Changed = result.StartStatus == SiteState.Patched || result.VerifyStatus == SiteState.Patched;
            if (result.Changed)
            {
                string backup = path + ".krisp-backup";
                if (!File.Exists(backup)) File.Copy(path, backup, false);
                string temporary = path + ".krisp-tmp";
                File.WriteAllBytes(temporary, data);
                try
                {
                    File.Replace(temporary, path, null);
                }
                catch (Exception replaceError)
                {
                    try
                    {
                        File.Copy(temporary, path, true);
                        File.Delete(temporary);
                    }
                    catch
                    {
                        try { File.Delete(temporary); } catch { }
                        throw replaceError;
                    }
                }
            }
            return result;
        }
    }

    public sealed class BootResult
    {
        public bool Patched;
        public bool Changed;
        public string Error;
    }

    // Adds a tiny executable stub that gives Phoenix a writable profile before its normal
    // startup code runs. This makes Krisp work when the patched EXE is opened directly.
    public static class PortableBoot
    {
        private sealed class EnvFixup
        {
            public int NameDispAt;
            public int NameOffset;
            public string Name;
            public int ValueDispAt;
            public int ValueOffset;
            public string Value;
            public int CallAt;
        }

        private static int AlignUp(int value, int alignment)
        {
            return checked(((value + alignment - 1) / alignment) * alignment);
        }

        private static int RvaToOffset(PeImage pe, uint rva)
        {
            return pe.RvaToOffset(rva);
        }

        private static string AsciiZ(byte[] data, int offset)
        {
            int end = offset;
            while (end < data.Length && data[end] != 0) end++;
            return Encoding.ASCII.GetString(data, offset, end - offset);
        }

        private static int FindSetEnvironmentIat(byte[] data, PeImage pe)
        {
            int peHeader = BitConverter.ToInt32(data, 0x3c);
            int optional = peHeader + 24;
            uint importsRva = BitConverter.ToUInt32(data, optional + 112 + 8);
            int descriptor = RvaToOffset(pe, importsRva);
            if (descriptor == 0) throw new InvalidDataException("Import directory is missing.");
            for (int index = 0; index < 4096; index++)
            {
                int entry = descriptor + index * 20;
                uint originalThunk = BitConverter.ToUInt32(data, entry);
                uint nameRva = BitConverter.ToUInt32(data, entry + 12);
                uint firstThunk = BitConverter.ToUInt32(data, entry + 16);
                if (originalThunk == 0 && nameRva == 0 && firstThunk == 0) break;
                int nameOffset = RvaToOffset(pe, nameRva);
                if (nameOffset == 0) continue;
                string dll = AsciiZ(data, nameOffset);
                if (!dll.Equals("kernel32.dll", StringComparison.OrdinalIgnoreCase)) continue;
                uint namesRva = originalThunk != 0 ? originalThunk : firstThunk;
                int thunkOffset = RvaToOffset(pe, namesRva);
                if (thunkOffset == 0) continue;
                for (int slot = 0; slot < 65536; slot++)
                {
                    ulong value = BitConverter.ToUInt64(data, thunkOffset + slot * 8);
                    if (value == 0) break;
                    if ((value >> 63) != 0) continue;
                    int hintOffset = RvaToOffset(pe, (uint)(value & 0xffffffffUL));
                    if (hintOffset == 0) continue;
                    if (AsciiZ(data, hintOffset + 2) == "SetEnvironmentVariableW") return checked((int)(firstThunk + (uint)(slot * 8)));
                }
            }
            throw new InvalidDataException("kernel32.dll!SetEnvironmentVariableW was not found in the import table.");
        }

        private static void CopyBytes(List<byte> destination, params byte[] bytes)
        {
            destination.AddRange(bytes);
        }

        private static void PutInt32(byte[] data, int offset, int value)
        {
            byte[] bytes = BitConverter.GetBytes(value);
            Buffer.BlockCopy(bytes, 0, data, offset, 4);
        }

        private static byte[] BuildStub(int newRva, int oldEntry, int originalCallTarget, int iatRva, string profileDir, int rawSize)
        {
            string local = Path.Combine(Path.Combine(profileDir, "AppData"), "Local");
            string roaming = Path.Combine(Path.Combine(profileDir, "AppData"), "Roaming");
            string temp = Path.Combine(local, "Temp");
            string[] names = new string[] { "USERPROFILE", "LOCALAPPDATA", "APPDATA", "TEMP", "TMP", "ProgramData" };
            string[] values = new string[]
            {
                profileDir,
                local,
                roaming,
                temp,
                temp,
                Path.Combine(profileDir, "ProgramData")
            };

            List<byte> code = new List<byte>();
            List<EnvFixup> fixes = new List<EnvFixup>();
            for (int i = 0; i < names.Length; i++)
            {
                EnvFixup fix = new EnvFixup();
                fix.Name = names[i];
                fix.Value = values[i];
                fix.NameDispAt = code.Count + 3;
                CopyBytes(code, 0x48, 0x8d, 0x0d, 0, 0, 0, 0);
                fix.ValueDispAt = code.Count + 3;
                CopyBytes(code, 0x48, 0x8d, 0x15, 0, 0, 0, 0);
                fix.CallAt = code.Count;
                CopyBytes(code, 0xff, 0x15, 0, 0, 0, 0);
                fixes.Add(fix);
            }
            int callCookieAt = code.Count;
            CopyBytes(code, 0xe8, 0, 0, 0, 0);
            int jumpBackAt = code.Count;
            CopyBytes(code, 0xe9, 0, 0, 0, 0);

            int dataOffset = AlignUp(code.Count, 8);
            int cursor = dataOffset;
            foreach (EnvFixup fix in fixes)
            {
                fix.NameOffset = cursor;
                cursor += Encoding.Unicode.GetByteCount(fix.Name + "\0");
                fix.ValueOffset = cursor;
                cursor += Encoding.Unicode.GetByteCount(fix.Value + "\0");
            }
            if (cursor > rawSize) throw new InvalidDataException("Profile path is too long to embed in the executable.");
            byte[] stub = new byte[rawSize];
            code.CopyTo(stub, 0);
            foreach (EnvFixup fix in fixes)
            {
                byte[] nameBytes = Encoding.Unicode.GetBytes(fix.Name + "\0");
                Buffer.BlockCopy(nameBytes, 0, stub, fix.NameOffset, nameBytes.Length);
                byte[] valueBytes = Encoding.Unicode.GetBytes(fix.Value + "\0");
                Buffer.BlockCopy(valueBytes, 0, stub, fix.ValueOffset, valueBytes.Length);
                PutInt32(stub, fix.NameDispAt, (newRva + fix.NameOffset) - (newRva + fix.NameDispAt + 4));
                PutInt32(stub, fix.ValueDispAt, (newRva + fix.ValueOffset) - (newRva + fix.ValueDispAt + 4));
                PutInt32(stub, fix.CallAt + 2, iatRva - (newRva + fix.CallAt + 6));
            }
            PutInt32(stub, callCookieAt + 1, originalCallTarget - (newRva + callCookieAt + 5));
            PutInt32(stub, jumpBackAt + 1, (oldEntry + 9) - (newRva + jumpBackAt + 5));
            return stub;
        }

        private static bool Same(byte[] a, byte[] b)
        {
            if (a.Length != b.Length) return false;
            for (int i = 0; i < a.Length; i++) if (a[i] != b[i]) return false;
            return true;
        }

        public static BootResult Patch(string path, string profileDir)
        {
            BootResult result = new BootResult();
            try
            {
                profileDir = Path.GetFullPath(profileDir).TrimEnd('\\');
                string backup = path + ".krisp-backup";
                byte[] current = File.ReadAllBytes(path);
                PeImage currentPe = PeImage.Parse(current);
                if (currentPe == null || currentPe.Machine != PeImage.MachineX64) return result;
                bool injected = false;
                foreach (Section s in currentPe.Sections) if (s.Name == ".krisp") injected = true;
                byte[] source;
                if (injected)
                {
                    if (!File.Exists(backup))
                    {
                        result.Patched = true;
                        return result;
                    }
                    source = File.ReadAllBytes(backup);
                }
                else source = current;

                PeImage pe = PeImage.Parse(source);
                if (pe == null || pe.Machine != PeImage.MachineX64) throw new InvalidDataException("Executable is not x64 PE.");
                int peHeader = BitConverter.ToInt32(source, 0x3c);
                int sectionCount = BitConverter.ToUInt16(source, peHeader + 6);
                int optionalSize = BitConverter.ToUInt16(source, peHeader + 20);
                int optional = peHeader + 24;
                int sectionTable = optional + optionalSize;
                int headersSize = BitConverter.ToInt32(source, optional + 60);
                int fileAlign = BitConverter.ToInt32(source, optional + 36);
                int sectionAlign = BitConverter.ToInt32(source, optional + 32);
                int oldEntry = BitConverter.ToInt32(source, optional + 16);
                int sizeImage = BitConverter.ToInt32(source, optional + 56);
                if (sectionTable + (sectionCount + 1) * 40 > headersSize) throw new InvalidDataException("PE headers have no room for the portable-profile stub.");
                int entryOffset = pe.RvaToOffset((uint)oldEntry);
                if (entryOffset == 0 || source[entryOffset] != 0x48 || source[entryOffset + 1] != 0x83 ||
                    source[entryOffset + 2] != 0xec || source[entryOffset + 3] != 0x28 || source[entryOffset + 4] != 0xe8)
                    throw new InvalidDataException("Unsupported executable entry-point prologue.");
                int originalCallTarget = oldEntry + 9 + BitConverter.ToInt32(source, entryOffset + 5);
                int iatRva = FindSetEnvironmentIat(source, pe);
                const int stubSize = 0x2000;
                int newRva = AlignUp(sizeImage, sectionAlign);
                int rawPointer = AlignUp(source.Length, fileAlign);
                byte[] stub = BuildStub(newRva, oldEntry, originalCallTarget, iatRva, profileDir, stubSize);
                byte[] output = new byte[checked(rawPointer + stubSize)];
                Buffer.BlockCopy(source, 0, output, 0, source.Length);
                Buffer.BlockCopy(stub, 0, output, rawPointer, stubSize);
                output[entryOffset + 4] = 0xe9;
                PutInt32(output, entryOffset + 5, newRva - (oldEntry + 9));
                int header = sectionTable + sectionCount * 40;
                byte[] sectionName = Encoding.ASCII.GetBytes(".krisp\0\0");
                Buffer.BlockCopy(sectionName, 0, output, header, 8);
                Buffer.BlockCopy(BitConverter.GetBytes(stubSize), 0, output, header + 8, 4);
                Buffer.BlockCopy(BitConverter.GetBytes(newRva), 0, output, header + 12, 4);
                Buffer.BlockCopy(BitConverter.GetBytes(stubSize), 0, output, header + 16, 4);
                Buffer.BlockCopy(BitConverter.GetBytes(rawPointer), 0, output, header + 20, 4);
                Buffer.BlockCopy(BitConverter.GetBytes(0x60000020U), 0, output, header + 36, 4);
                Buffer.BlockCopy(BitConverter.GetBytes((ushort)(sectionCount + 1)), 0, output, peHeader + 6, 2);
                Buffer.BlockCopy(BitConverter.GetBytes(newRva + AlignUp(stubSize, sectionAlign)), 0, output, optional + 56, 4);
                Buffer.BlockCopy(BitConverter.GetBytes(BitConverter.ToInt32(source, optional + 4) + stubSize), 0, output, optional + 4, 4);
                Buffer.BlockCopy(BitConverter.GetBytes(0), 0, output, optional + 64, 4);

                if (injected && Same(current, output))
                {
                    result.Patched = true;
                    return result;
                }
                if (!File.Exists(backup)) File.Copy(path, backup, false);
                string temporary = path + ".krisp-tmp";
                File.WriteAllBytes(temporary, output);
                try
                {
                    File.Replace(temporary, path, null);
                }
                catch
                {
                    try
                    {
                        File.Copy(temporary, path, true);
                        File.Delete(temporary);
                    }
                    catch
                    {
                        try { File.Delete(temporary); } catch { }
                        throw;
                    }
                }
                result.Patched = true;
                result.Changed = true;
            }
            catch (Exception ex)
            {
                result.Error = ex.Message;
            }
            return result;
        }
    }
}
'@

try {
    Add-Type -TypeDefinition $cs -Language CSharp
} catch {
    Write-Host 'Could not initialize the built-in patcher.' -ForegroundColor Red
    Write-Host $_.Exception.Message -ForegroundColor Red
    exit 2
}

$files = @(Get-ChildItem -LiteralPath $dir -File -Force | Where-Object {
    $_.Extension -ieq '.exe' -or $_.Extension -ieq '.dll'
} | Sort-Object Name)

if ($files.Count -eq 0) {
    Write-Host 'No EXE or DLL files were found beside this script.' -ForegroundColor Red
    Write-Host 'Move Enable-Krisp.cmd into the extracted Discord Phoenix folder and run it there.' -ForegroundColor Red
    exit 1
}

function Get-SiteLabel($result) {
    $parts = New-Object System.Collections.Generic.List[string]
    if ($result.StartStatus -ne [PhoenixKrisp.SiteState]::Missing) { $parts.Add('host-status') }
    if ($result.VerifyStatus -ne [PhoenixKrisp.SiteState]::Missing) { $parts.Add('signature-check') }
    return ($parts -join ' + ')
}

$targets = 0
$patched = 0
$already = 0
$failed = 0
$filesToPatch = 0

foreach ($file in $files) {
    Write-Host ('  Checking ' + $file.Name + ' ... ') -NoNewline
    try {
        $result = [PhoenixKrisp.Patcher]::PatchFile($file.FullName)
    } catch [System.IO.IOException] {
        Write-Host 'LOCKED' -ForegroundColor Red
        Write-Host '    Close Discord Phoenix completely (including the tray icon), then run this again.' -ForegroundColor Yellow
        $failed++
        continue
    } catch [System.UnauthorizedAccessException] {
        Write-Host 'ACCESS DENIED' -ForegroundColor Red
        Write-Host '    Move the extracted folder somewhere writable, or run this command as administrator.' -ForegroundColor Yellow
        $failed++
        continue
    } catch {
        Write-Host 'FAILED' -ForegroundColor Red
        Write-Host ('    ' + $_.Exception.Message) -ForegroundColor Red
        $failed++
        continue
    }

    if (-not $result.IsKrispTarget) {
        Write-Host 'not a Krisp host binary'
        continue
    }

    if ($result.Success) {
        $targets++
        $label = Get-SiteLabel $result
        if ($result.Changed) {
            $patched++
            Write-Host ('PATCHED (' + $label + ')') -ForegroundColor Green
            Write-Host ('    Original saved as ' + $file.Name + '.krisp-backup')
        } else {
            $already++
            Write-Host ('already patched (' + $label + ')') -ForegroundColor Green
        }
    } else {
        $failed++
        Write-Host 'UNSUPPORTED LAYOUT' -ForegroundColor Red
        if ($result.Error) { Write-Host ('    ' + $result.Error) -ForegroundColor Yellow }
    }
}

Write-Host ''
if ($targets -eq 0) {
    Write-Host 'No patchable Krisp host check was found.' -ForegroundColor Red
    Write-Host 'This does not look like a supported Windows Discord Phoenix build, or its binaries are already different.' -ForegroundColor Red
    exit 1
}

if ($failed -gt 0 -and $targets -eq 0) {
    Write-Host 'Krisp could not be enabled because the binaries could not be patched.' -ForegroundColor Red
    exit 1
}

if ($patched -gt 0) {
    Write-Host ('Krisp enabled: patched ' + $patched + ' file(s).') -ForegroundColor Green
} else {
    Write-Host ('Krisp is already enabled in ' + $already + ' file(s); nothing needed changing.') -ForegroundColor Green
}

if ($failed -gt 0) {
    Write-Host ('Warning: ' + $failed + ' file(s) could not be processed.') -ForegroundColor Yellow
}

$exeName = $null
foreach ($candidate in @('DiscordDevelopment.exe', 'Discord.exe', 'DiscordCanary.exe', 'DiscordPTB.exe', 'discord.exe')) {
    if (Test-Path -LiteralPath (Join-Path $dir $candidate) -PathType Leaf) { $exeName = $candidate; break }
}

$parent = Split-Path -Parent ($dir.TrimEnd('\'))
$profile = Join-Path $parent 'Discord Phoenix Data'
$local = Join-Path $profile 'AppData\Local'
$roaming = Join-Path $profile 'AppData\Roaming'
$temp = Join-Path $local 'Temp'
$programData = Join-Path $profile 'ProgramData'
$bootOk = $false

if ($null -ne $exeName) {
    Write-Host ('  Patching ' + $exeName + ' for direct launch ... ') -NoNewline
    try {
        $boot = [PhoenixKrisp.PortableBoot]::Patch((Join-Path $dir $exeName), $profile)
        if ($boot.Error) {
            Write-Host 'NOT APPLIED' -ForegroundColor Yellow
            Write-Host ('    ' + $boot.Error) -ForegroundColor Yellow
            Write-Host '    You can still start through this script; direct EXE launch will use the normal Windows profile.' -ForegroundColor Yellow
        } elseif ($boot.Changed) {
            $bootOk = $true
            Write-Host 'PATCHED' -ForegroundColor Green
            Write-Host ('    Embedded portable profile support. Backup: ' + $exeName + '.krisp-backup')
        } elseif ($boot.Patched) {
            $bootOk = $true
            Write-Host 'already patched' -ForegroundColor Green
        }
    } catch {
        Write-Host 'NOT APPLIED' -ForegroundColor Yellow
        Write-Host ('    ' + $_.Exception.Message) -ForegroundColor Yellow
    }
}

Write-Host ''
if ($bootOk) {
    Write-Host 'Done. You can now open the patched Phoenix executable directly; the CMD is only needed for patching.' -ForegroundColor Green
    Write-Host ('Portable profile folder: ' + $profile)
}

if (-not $noLaunch) {
    if ($null -eq $exeName) {
        Write-Host 'Patched, but no Phoenix executable was found to launch.' -ForegroundColor Yellow
        exit 0
    }

    foreach ($folder in @($temp, $roaming, $programData)) {
        if (-not (Test-Path -LiteralPath $folder)) { [System.IO.Directory]::CreateDirectory($folder) | Out-Null }
    }

    $env:USERPROFILE = $profile
    $env:LOCALAPPDATA = $local
    $env:APPDATA = $roaming
    $env:TEMP = $temp
    $env:TMP = $temp
    $env:ProgramData = $programData

    Write-Host ('Starting ' + $exeName + ' with a writable profile...')
    Write-Host ('Profile folder: ' + $profile)
    if ($forward.Count -gt 0) {
        Start-Process -FilePath (Join-Path $dir $exeName) -WorkingDirectory $dir -ArgumentList $forward.ToArray()
    } else {
        Start-Process -FilePath (Join-Path $dir $exeName) -WorkingDirectory $dir
    }
    Write-Host 'Done. Look for Krisp under Settings > Voice & Video > Noise Suppression.'
} else {
    Write-Host 'Launch skipped (--no-launch).'
}
exit 0
