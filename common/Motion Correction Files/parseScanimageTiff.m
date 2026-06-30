function [movStruct, nSlices, nChannels, siStruct, metadata] = parseScanimageTiff(mov, siStruct, movNum)
% parseScanimageTiff
%
% Organize a ScanImage TIFF movie into slice/channel structure and, when
% needed, read ScanImage metadata directly from a TIFF file.
%
% Usage examples:
%
%   % Original usage, when siStruct is already available:
%   [movStruct, nSlices, nChannels] = parseScanimageTiff(mov, siStruct);
%
%   % New usage, read metadata from the TIFF file used to generate mov:
%   [movStruct, nSlices, nChannels, siStruct, metadata] = ...
%       parseScanimageTiff(mov, 'FOV1_00004_00001.tif');
%
%   % New usage, read both movie and metadata from a TIFF file:
%   [movStruct, nSlices, nChannels, siStruct, metadata] = ...
%       parseScanimageTiff('FOV1_00004_00001.tif');
%
% Inputs:
%   mov      : movie array [Y X frames], or a TIFF filename
%   siStruct : ScanImage metadata struct, raw metadata text, or TIFF filename
%   movNum   : movie number for multi-file acquisitions, default = 1
%
% Outputs:
%   movStruct : movStruct.slice(sl).channel(ch).mov
%   nSlices   : number of real slices after flyback removal
%   nChannels : number of saved channels
%   siStruct  : parsed ScanImage metadata struct
%   metadata  : additional metadata, including raw metadata text and timing
%
% Notes:
%   This version supports newer ScanImage metadata with fields such as:
%       SI.VERSION_MAJOR = 2026
%       SI.hRoiManager.scanFrameRate
%       SI.hChannels.channelSave
%       SI.hFastZ.enable
%
%   The function preserves compatibility with older SI4/SI5 style structs
%   as much as possible.

if nargin < 2
    siStruct = [];
end

if nargin < 3 || isempty(movNum)
    movNum = 1;
end

metadata = struct();

%% If mov itself is a TIFF filename, read both movie and metadata.
if isTextScalar(mov)
    tiffFile = char(mov);
    metadata = readScanImageMetadataFromTiff(tiffFile);
    siStruct = metadata.siStruct;
    mov = readTiffStack(tiffFile);

%% If siStruct is a TIFF filename, read metadata from that TIFF file.
elseif isTextScalar(siStruct)
    siTextOrFile = char(siStruct);

    if exist(siTextOrFile, 'file') == 2
        metadata = readScanImageMetadataFromTiff(siTextOrFile);
        siStruct = metadata.siStruct;
    else
        % Treat input as raw metadata text rather than a filename.
        metadata = parseScanImageMetadataText(siTextOrFile);
        siStruct = metadata.siStruct;
    end

%% If siStruct was provided as a struct, keep it.
elseif isstruct(siStruct)
    metadata.siStruct = siStruct;

else
    error(['siStruct must be a ScanImage metadata struct, a TIFF filename, ', ...
        'raw metadata text, or empty when mov is a TIFF filename.']);
end

%% Normalize metadata root.
% After this block, si is the struct whose fields are VERSION_MAJOR,
% hFastZ, hChannels, etc., whenever possible.
si = getScanImageRoot(siStruct);

%% Determine ScanImage version and acquisition layout.
versionMajor = getVersionMajor(si);

if ~isnan(versionMajor) && versionMajor >= 2016
    % ScanImage 2016 and later, including 2023 and 2026.
    fZ = getNestedField(si, {'hFastZ', 'enable'}, false);
    nChannels = getSavedChannelCount(si);

    if fZ
        nSlices = getNestedField(si, {'hFastZ', 'numFramesPerVolume'}, 1);
        siStruct.fastZDiscardFlybackFrames = getNestedField(si, {'hFastZ', 'discardFlybackFrames'}, 0);
    else
        nSlices = 1;
        siStruct.fastZDiscardFlybackFrames = 0;
    end

elseif isfield(siStruct, 'SI4')
    si = siStruct.SI4;
    fZ = getNestedField(si, {'fastZEnable'}, false);
    nChannels = numel(getNestedField(si, {'channelsSave'}, 1));
    siStruct.fastZDiscardFlybackFrames = getNestedField(si, {'fastZDiscardFlybackFrames'}, 0);
    nSlices = getNestedField(si, {'stackNumSlices'}, 1) + ...
        double(fZ) * siStruct.fastZDiscardFlybackFrames;

elseif isfield(siStruct, 'SI5')
    si = siStruct.SI5;
    fZ = getNestedField(si, {'fastZEnable'}, false);
    nChannels = numel(getNestedField(si, {'channelsSave'}, 1));
    siStruct.fastZDiscardFlybackFrames = getNestedField(si, {'fastZDiscardFlybackFrames'}, 0);
    nSlices = getNestedField(si, {'stackNumSlices'}, 1) + ...
        double(fZ) * siStruct.fastZDiscardFlybackFrames;

elseif isfield(siStruct, 'SI')
    % Older parsed structure with SI as the root field.
    si = siStruct.SI;
    fZ = getNestedField(si, {'hFastZ', 'enable'}, false);
    nChannels = getSavedChannelCount(si);

    if fZ
        nSlices = getNestedField(si, {'hFastZ', 'numFramesPerVolume'}, 1);
        siStruct.fastZDiscardFlybackFrames = getNestedField(si, {'hFastZ', 'discardFlybackFrames'}, 0);
    else
        nSlices = 1;
        siStruct.fastZDiscardFlybackFrames = 0;
    end

elseif isfield(siStruct, 'software') && isfield(siStruct.software, 'version') && siStruct.software.version < 4
    % ScanImage 3 file.
    fZ = false;
    nSlices = 1;
    nChannels = siStruct.acq.numberOfChannelsSave;
    siStruct.fastZDiscardFlybackFrames = 0;

else
    error('Movie is from an unidentified ScanImage version, or metadata is improperly formatted.');
end

%% Copy data into structure.
nSet = nSlices * nChannels;
nCumFrame = (movNum - 1) * size(mov, 3);
firstInd = mod(nCumFrame + (1:nSet) - 1, nSet) + 1;

flybackFrames = double(fZ) * getNestedField(siStruct, {'fastZDiscardFlybackFrames'}, 0);
nRealSlices = nSlices - flybackFrames;

if nRealSlices < 1
    error('nSlices after removing flyback frames is less than 1. Check ScanImage metadata.');
end

movStruct = struct();

for sl = 1:nRealSlices
    for ch = 1:nChannels
        frameSetIndex = ch + (sl - 1) * nChannels;
        frameInd = find(firstInd == frameSetIndex, 1, 'first');

        if isempty(frameInd)
            movStruct.slice(sl).channel(ch).mov = [];
        else
            movStruct.slice(sl).channel(ch).mov = mov(:, :, frameInd:nSet:end);
        end
    end
end

nSlices = nRealSlices;

%% Add a small summary to metadata.
metadata.nSlices = nSlices;
metadata.nChannels = nChannels;
metadata.fastZEnable = logical(fZ);
metadata.fastZDiscardFlybackFrames = flybackFrames;
metadata.nFramesTotal = size(mov, 3);

end

%% ------------------------------------------------------------------------
function tf = isTextScalar(x)
tf = ischar(x) || (isstring(x) && isscalar(x));
end

%% ------------------------------------------------------------------------
function si = getScanImageRoot(siStruct)
% Return the ScanImage root struct. Handles either:
%   siStruct.VERSION_MAJOR
% or:
%   siStruct.SI.VERSION_MAJOR

if isfield(siStruct, 'VERSION_MAJOR') || isfield(siStruct, 'hRoiManager') || isfield(siStruct, 'hChannels')
    si = siStruct;
elseif isfield(siStruct, 'SI') && isstruct(siStruct.SI)
    si = siStruct.SI;
else
    si = siStruct;
end
end

%% ------------------------------------------------------------------------
function versionMajor = getVersionMajor(si)
versionMajor = NaN;

if ~isstruct(si) || ~isfield(si, 'VERSION_MAJOR')
    return;
end

v = si.VERSION_MAJOR;

if isnumeric(v)
    versionMajor = double(v);
elseif ischar(v) || isstring(v)
    v = char(v);
    token = regexp(v, '\d+', 'match', 'once');
    if ~isempty(token)
        versionMajor = str2double(token);
    end
end
end

%% ------------------------------------------------------------------------
function nChannels = getSavedChannelCount(si)
% ScanImage hChannels.channelSave can be scalar, vector, logical, or text.

channelSave = getNestedField(si, {'hChannels', 'channelSave'}, []);

if isempty(channelSave)
    channelsActive = getNestedField(si, {'hChannels', 'channelsActive'}, []);
    if isempty(channelsActive)
        nChannels = 1;
    else
        nChannels = numel(channelsActive);
    end
elseif isnumeric(channelSave) || islogical(channelSave)
    nChannels = numel(channelSave);
elseif ischar(channelSave) || isstring(channelSave)
    channelSave = strtrim(char(channelSave));
    nums = str2num(channelSave); %#ok<ST2NM>
    if isempty(nums)
        nChannels = 1;
    else
        nChannels = numel(nums);
    end
else
    nChannels = numel(channelSave);
end

if nChannels < 1
    nChannels = 1;
end
end

%% ------------------------------------------------------------------------
function value = getNestedField(S, fieldList, defaultValue)
value = defaultValue;

try
    tmp = S;
    for i = 1:numel(fieldList)
        if ~isstruct(tmp) || ~isfield(tmp, fieldList{i})
            return;
        end
        tmp = tmp.(fieldList{i});
    end
    value = tmp;
catch
    value = defaultValue;
end
end

%% ------------------------------------------------------------------------
function metadata = readScanImageMetadataFromTiff(tiffFile)
% Read ScanImage metadata from a TIFF file.
% This uses imfinfo first, so it does not require ScanImageTiffReader.

if exist(tiffFile, 'file') ~= 2
    error('Could not find TIFF file: %s', tiffFile);
end

info = imfinfo(tiffFile);

rawText = '';

% ScanImage global metadata is often in the Software field.
if isfield(info(1), 'Software') && ~isempty(info(1).Software)
    rawText = info(1).Software;
end

% Some files store additional metadata in ImageDescription.
firstDescription = '';
if isfield(info(1), 'ImageDescription') && ~isempty(info(1).ImageDescription)
    firstDescription = info(1).ImageDescription;
end

% If the Software field does not contain SI metadata, use ImageDescription.
if isempty(rawText) || ~contains(rawText, 'SI.')
    if contains(firstDescription, 'SI.')
        rawText = firstDescription;
    end
end

metadata = parseScanImageMetadataText(rawText);
metadata.sourceFile = tiffFile;
metadata.imfinfo = info;
metadata.firstImageDescription = firstDescription;
metadata.frameDescriptions = extractFrameDescriptionsFromImfinfo(info);
metadata.frameMetadata = parseFrameDescriptions(metadata.frameDescriptions);
metadata.timing = extractTimingFields(metadata);
end

%% ------------------------------------------------------------------------
function metadata = parseScanImageMetadataText(rawText)
metadata = struct();
metadata.rawText = rawText;
metadata.siStruct = parseScanImageText(rawText, 'SI');
metadata.SI = metadata.siStruct;
metadata.globalLines = extractKeyValueLines(rawText);
metadata.timing = extractTimingFields(metadata);
end

%% ------------------------------------------------------------------------
function S = parseScanImageText(txt, rootName)
% Parse lines like:
%   SI.hRoiManager.scanFrameRate = 15.23
% into:
%   S.hRoiManager.scanFrameRate = 15.23

S = struct();

if isempty(txt)
    return;
end

lines = splitlines(string(txt));
rootPrefix = rootName + ".";

for iLine = 1:numel(lines)
    line = strtrim(lines(iLine));

    if strlength(line) == 0 || ~startsWith(line, rootPrefix)
        continue;
    end

    eqIdx = strfind(char(line), '=');
    if isempty(eqIdx)
        continue;
    end

    eqIdx = eqIdx(1);
    lineChar = char(line);
    lhs = strtrim(lineChar(1:eqIdx - 1));
    rhs = strtrim(lineChar(eqIdx + 1:end));

    fieldPath = extractAfter(string(lhs), strlength(rootPrefix));
    fieldPath = char(fieldPath);

    if isempty(fieldPath)
        continue;
    end

    value = parseScanImageValue(rhs);
    S = setNestedField(S, fieldPath, value);
end
end

%% ------------------------------------------------------------------------
function value = parseScanImageValue(rhs)
rhs = strtrim(rhs);

if isempty(rhs)
    value = [];
    return;
end

if endsWith(rhs, ';')
    rhs = strtrim(rhs(1:end - 1));
end

if strcmp(rhs, '[]')
    value = [];
    return;
end

if strcmp(rhs, 'true')
    value = true;
    return;
elseif strcmp(rhs, 'false')
    value = false;
    return;
end

if numel(rhs) >= 2 && rhs(1) == '''' && rhs(end) == ''''
    value = rhs(2:end - 1);
    value = strrep(value, '''''', '''');
    return;
end

numVal = str2double(rhs);
if ~isnan(numVal)
    value = numVal;
    return;
end

if startsWith(rhs, '[') && endsWith(rhs, ']')
    try
        value = str2num(rhs); %#ok<ST2NM>
        return;
    catch
    end
end

try
    value = eval(rhs); %#ok<EVLDIR>
catch
    value = rhs;
end
end

%% ------------------------------------------------------------------------
function S = setNestedField(S, fieldPath, value)
parts = strsplit(fieldPath, '.');
parts = parts(~cellfun(@isempty, parts));

for i = 1:numel(parts)
    parts{i} = matlab.lang.makeValidName(parts{i});
end

if isempty(parts)
    return;
end

S = setNestedFieldRecursive(S, parts, value);
end

%% ------------------------------------------------------------------------
function S = setNestedFieldRecursive(S, parts, value)
thisField = parts{1};

if numel(parts) == 1
    S.(thisField) = value;
else
    if ~isfield(S, thisField) || ~isstruct(S.(thisField))
        S.(thisField) = struct();
    end
    S.(thisField) = setNestedFieldRecursive(S.(thisField), parts(2:end), value);
end
end

%% ------------------------------------------------------------------------
function linesOut = extractKeyValueLines(txt)
linesOut = struct('key', {}, 'valueText', {}, 'lineNumber', {});

if isempty(txt)
    return;
end

lines = splitlines(string(txt));

for iLine = 1:numel(lines)
    line = strtrim(lines(iLine));

    if strlength(line) == 0
        continue;
    end

    eqIdx = strfind(char(line), '=');
    if isempty(eqIdx)
        continue;
    end

    eqIdx = eqIdx(1);
    lineChar = char(line);

    newEntry.key = strtrim(lineChar(1:eqIdx - 1));
    newEntry.valueText = strtrim(lineChar(eqIdx + 1:end));
    newEntry.lineNumber = iLine;

    linesOut(end + 1) = newEntry; %#ok<AGROW>
end
end

%% ------------------------------------------------------------------------
function frameDescriptions = extractFrameDescriptionsFromImfinfo(info)
frameDescriptions = cell(numel(info), 1);

for iFrame = 1:numel(info)
    if isfield(info(iFrame), 'ImageDescription') && ~isempty(info(iFrame).ImageDescription)
        frameDescriptions{iFrame} = info(iFrame).ImageDescription;
    else
        frameDescriptions{iFrame} = '';
    end
end
end

%% ------------------------------------------------------------------------
function frameMetadata = parseFrameDescriptions(frameDescriptions)
frameMetadata = struct('rawText', {}, 'values', {});

if isempty(frameDescriptions)
    return;
end

if ischar(frameDescriptions) || isstring(frameDescriptions)
    frameDescriptions = cellstr(frameDescriptions);
end

for iFrame = 1:numel(frameDescriptions)
    desc = frameDescriptions{iFrame};

    if isstring(desc)
        desc = char(desc);
    end

    thisValues = struct();
    kvLines = extractKeyValueLines(desc);

    for iLine = 1:numel(kvLines)
        key = matlab.lang.makeValidName(kvLines(iLine).key);
        thisValues.(key) = parseScanImageValue(kvLines(iLine).valueText);
    end

    frameMetadata(iFrame).rawText = desc; %#ok<AGROW>
    frameMetadata(iFrame).values = thisValues; %#ok<AGROW>
end
end

%% ------------------------------------------------------------------------
function timing = extractTimingFields(metadata)
timing = struct();

if isfield(metadata, 'SI')
    SI = metadata.SI;
elseif isfield(metadata, 'siStruct')
    SI = getScanImageRoot(metadata.siStruct);
else
    SI = struct();
end

timing.scanFrameRate_Hz = getNestedField(SI, {'hRoiManager', 'scanFrameRate'}, NaN);
timing.scanFramePeriod_s = getNestedField(SI, {'hRoiManager', 'scanFramePeriod'}, NaN);
timing.scanVolumeRate_Hz = getNestedField(SI, {'hRoiManager', 'scanVolumeRate'}, NaN);
timing.linePeriod_s = getNestedField(SI, {'hRoiManager', 'linePeriod'}, NaN);
timing.linesPerFrame = getNestedField(SI, {'hRoiManager', 'linesPerFrame'}, NaN);
timing.pixelsPerLine = getNestedField(SI, {'hRoiManager', 'pixelsPerLine'}, NaN);

timing.frameTimestamps_sec = [];
timing.acqTriggerTimestamps_sec = [];
timing.estimatedFramePeriod_s = NaN;
timing.estimatedFrameRate_Hz = NaN;

if ~isfield(metadata, 'frameMetadata') || isempty(metadata.frameMetadata)
    return;
end

frameMetadata = metadata.frameMetadata;
frameTimestamps = nan(numel(frameMetadata), 1);
acqTriggerTimestamps = nan(numel(frameMetadata), 1);

for iFrame = 1:numel(frameMetadata)
    vals = frameMetadata(iFrame).values;

    if isfield(vals, 'frameTimestamps_sec')
        frameTimestamps(iFrame) = vals.frameTimestamps_sec;
    end

    if isfield(vals, 'acqTriggerTimestamps_sec')
        acqTriggerTimestamps(iFrame) = vals.acqTriggerTimestamps_sec;
    end
end

timing.frameTimestamps_sec = frameTimestamps;
timing.acqTriggerTimestamps_sec = acqTriggerTimestamps;

validTs = frameTimestamps(~isnan(frameTimestamps));
if numel(validTs) > 1
    timing.estimatedFramePeriod_s = median(diff(validTs));
    timing.estimatedFrameRate_Hz = 1 / timing.estimatedFramePeriod_s;
end
end

%% ------------------------------------------------------------------------
function mov = readTiffStack(tiffFile)
info = imfinfo(tiffFile);
nFrames = numel(info);
height = info(1).Height;
width = info(1).Width;

sampleFrame = imread(tiffFile, 1, 'Info', info);
mov = zeros(height, width, nFrames, 'like', sampleFrame);
mov(:, :, 1) = sampleFrame;

for iFrame = 2:nFrames
    mov(:, :, iFrame) = imread(tiffFile, iFrame, 'Info', info);
end
end
