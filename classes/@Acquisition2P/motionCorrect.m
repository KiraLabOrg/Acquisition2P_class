function motionCorrect(obj,writeDir,movieOrder,motionCorrectionFunction,namingFunction,varargin)
%Wrapper function managing motion correction of an acquisition object
%
%motionCorrect(obj,writeDir,motionCorrectionFunction,namingFunction)
%
%writeDir is an optional argument specifying location to write motion
%   corrected data to, defaults to obj.defaultDir\Corrected
%motionCorrectionFunction is a handle to a motion correction function,
%   and is optional only if acquisition already has a function handle
%   assigned to motionCorectionFunction field. If argument is provided,
%   function handle overwrites field in acq obj.
%namingFunction is a handle to a function for naming. If empty, uses
%   default naming function which is a local function of motionCorrect.
%   All naming functions must take in the following arguments (in
%   order): obj.acqName, nSlice, nChannel, movNum.
%
% Optional name-value pairs (append after namingFunction):
%   'UseParallel'  logical scalar  Run outer movie loop with parfor.
%                                  Requires a parallel pool to already
%                                  exist (or MATLAB will start one).
%                                  Default: false  (serial, same as before).
%
%   The reference movie (obj.motionRefMovNum) is always processed first so
%   that obj.motionRefImage is populated before other workers start, both
%   in serial and parallel modes.
%
%   Any remaining arguments are forwarded as before (e.g. ajp on Orchestra).

%% Parse UseParallel from varargin, keeping legacy args intact
useParallel        = false;
remaining_varargin = varargin;
k = find(cellfun(@(x) ischar(x) && strcmpi(x,'UseParallel'), remaining_varargin), 1);
if ~isempty(k) && k < numel(remaining_varargin)
    useParallel = logical(remaining_varargin{k+1});
    remaining_varargin([k, k+1]) = [];
end

%% Error checking and input handling
if ~exist('motionCorrectionFunction', 'var')
    motionCorrectionFunction = [];
end

if nargin < 5 || isempty(namingFunction)
    namingFunction = @defaultNamingFunction;
end

if isempty(motionCorrectionFunction) && isempty(obj.motionCorrectionFunction)
    error('Function for correction not provided as argument or specified in acquisition object');
elseif isempty(motionCorrectionFunction)
    motionCorrectionFunction = obj.motionCorrectionFunction;
else
    obj.motionCorrectionFunction = motionCorrectionFunction;
end

motionCorrectionFunctionName = func2str(motionCorrectionFunction);
fprintf('\nMotion-correction function: %s\n',motionCorrectionFunctionName)

if isempty(obj.acqName)
    error('Acquisition Name Unspecified'),
end

if ~exist('writeDir', 'var') || isempty(writeDir)
    if isempty(obj.defaultDir)
        error('Default Directory unspecified'),
    else
        writeDir = fullfile(obj.defaultDir,'Corrected');
    end
end

if isempty(obj.defaultDir)
    obj.defaultDir = writeDir;
end

if isempty(obj.motionRefMovNum)
    if length(obj.Movies)==1
        obj.motionRefMovNum = 1;
    else
        error('Motion Correction Reference not identified');
    end
end

% Legacy Orchestra job-processor argument
if ~isempty(remaining_varargin)
    ajp = remaining_varargin{1};
end

%%%%%% LEGACY PART (commented out by SK 17/03/08) %%%%%%
% Collecting movie info
% [nSlices, nChannels] = collectMovieInfo(movNum);
%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%

%% Build processing order
nMovies   = length(obj.Movies);
refMovNum = obj.motionRefMovNum;

if isempty(obj.motionRefMovNum)
    obj.motionRefMovNum = floor(nMovies/2);
end

if ~exist('movieOrder','var') || isempty(movieOrder)
    movieOrder = 1:nMovies;
    movieOrder([1 refMovNum]) = [refMovNum 1];
end

fprintf('[motionCorrect] Mode: %s  |  %d movies  |  reference: #%d\n', ...
    iif(useParallel,'PARALLEL','serial'), numel(movieOrder), refMovNum);

%% Allocate output collector
perMovResults = cell(nMovies, 1);
scanImageMetadata = [];

%% ── Step A: Reference movie first (always serial) ───────────────────────────
%
% lucasKanade_plus_nonrigid writes obj.motionRefImage during 'identify'.
% Other movies must align to that image, so the reference must be fully
% processed — and its result merged back into obj — before any other worker
% starts.  In serial mode this is guaranteed by movieOrder; in parallel mode
% we enforce it explicitly here.

if ~obj.motionCorrectionDone(refMovNum)
    fprintf('\n[motionCorrect] Processing reference movie (#%d) first...\n', refMovNum);
    perMovResults{refMovNum} = correctOneMovie( ...
        obj, refMovNum, nMovies, writeDir, ...
        namingFunction, motionCorrectionFunction, motionCorrectionFunctionName);
    % Merge immediately so obj.motionRefImage is set before other workers start
    [obj, scanImageMetadata] = mergeOneResult(obj, refMovNum, perMovResults{refMovNum}, scanImageMetadata);
    if ~useParallel
        % Serial checkpoint
        if isunix; ajp.saveCurrentAcq; else; obj.save; end
    end
else
    fprintf('\n[motionCorrect] Reference movie (#%d) already done — skipping.\n', refMovNum);
end

%% ── Step B: Remaining movies — parfor (numPar=0 gives serial for-loop) ──────
% parfor requires consecutive integers as the loop variable, so we iterate
% 1:nMovies and use a logical mask to skip movies that shouldn't run.
remainingOrder = movieOrder(movieOrder ~= refMovNum);

% Logical mask: true for movies that still need processing
shouldProcess      = false(1, nMovies);
shouldProcess(remainingOrder) = true;
motionDoneSnapshot = obj.motionCorrectionDone;   % broadcast; ref result now baked in
shouldProcess      = shouldProcess & ~motionDoneSnapshot;

numPar = 0;
if useParallel; numPar = Inf; end

parfor (movNum = 1:nMovies, numPar) %#ok<PFBNS>
    if ~shouldProcess(movNum)
        continue
    end
    fprintf('\n[Movie %03d/%03d] Starting...\n', movNum, nMovies)
    perMovResults{movNum} = correctOneMovie( ...
        obj, movNum, nMovies, writeDir, ...
        namingFunction, motionCorrectionFunction, motionCorrectionFunctionName);
end

%% ── Step C: Merge remaining results, checkpoint ─────────────────────────────
for movNum = remainingOrder
    if isempty(perMovResults{movNum})
        continue   % was already done before this run
    end
    [obj, scanImageMetadata] = mergeOneResult(obj, movNum, perMovResults{movNum}, scanImageMetadata);
    if ~useParallel
        if isunix; ajp.saveCurrentAcq; else; obj.save; end
    end
end

%% Finalise
if all(obj.motionCorrectionDone)
    obj.metaDataSI = scanImageMetadata;

    if verLessThan('matlab', 'R2014a')
        acqVarName = genvarname(obj.acqName);
        eval([acqVarName ' = obj;'])
    else
        acqVarName = matlab.lang.makeValidName(obj.acqName);
        eval([acqVarName ' = obj;'])
    end

    save(fullfile(obj.defaultDir, acqVarName), acqVarName)
    display('Motion Correction Completed!')
end
end

%% ── Local helpers ────────────────────────────────────────────────────────────

function result = correctOneMovie(obj, movNum, nMovies, writeDir, ...
        namingFunction, motionCorrectionFunction, motionCorrectionFunctionName)
%correctOneMovie  Process one raw movie: shift-correct, MC, write TIFFs.
%   Returns a plain struct so parfor can collect it as a sliced output.

fprintf('Loading Movie #%03.0f of #%03.0f\n', movNum, nMovies)
[mov, scanImageMetadata] = obj.readRaw(movNum, 'single');

if obj.binFactor > 1
    mov = binSpatial(mov, obj.binFactor);
end

fprintf('Line Shift Correcting Movie #%03.0f of #%03.0f\n', movNum, nMovies)
mov = correctLineShift(mov);
try
    [movStruct, nSlices, nChannels] = parseScanimageTiff(mov, scanImageMetadata, movNum);
catch
    error('parseScanimageTiff failed to parse metadata for movie %d', movNum)
end
clear mov

fprintf('Identifying Motion Correction for Movie #%03.0f of #%03.0f\n', movNum, nMovies)
motionCorrectionFunction(obj, movStruct, scanImageMetadata, movNum, 'identify');

fprintf('Applying Motion Correction for Movie #%03.0f of #%03.0f\n', movNum, nMovies)
if strcmp(motionCorrectionFunctionName, 'withinFile_fullFrame_fft')
    [~, movStruct] = motionCorrectionFunction(obj, movStruct, scanImageMetadata, movNum, 'apply');
else
    movStruct = motionCorrectionFunction(obj, movStruct, scanImageMetadata, movNum, 'apply');
end

fnCell = cell(nSlices, nChannels);
szCell = cell(nSlices, nChannels);
for nSlice = 1:nSlices
    for nChannel = 1:nChannels
        movFileName = feval(namingFunction, obj.acqName, nSlice, nChannel, movNum);
        fnCell{nSlice, nChannel} = fullfile(writeDir, movFileName);
        szCell{nSlice, nChannel} = size(movStruct.slice(nSlice).channel(nChannel).mov);

        fprintf('Writing Movie #%03.0f of #%03.0f\n', movNum, nMovies)
        count     = 0;
        err_count = 0;
        while count == err_count && count < 10
            count = count + 1;
            try
                tiffWrite(movStruct.slice(nSlice).channel(nChannel).mov, movFileName, writeDir, 'int16');
            catch
                err_count = err_count + 1;
                fprintf('tiffWrite Error %d\n', err_count)
                pause(60);
            end
        end
    end
end

result.fileNames = fnCell;
result.sizes     = szCell;
result.nSlices   = nSlices;
result.nChannels = nChannels;
result.meta      = scanImageMetadata;
end


function [obj, scanImageMetadata] = mergeOneResult(obj, movNum, r, scanImageMetadata)
%mergeOneResult  Write one correctOneMovie result back into obj.
for nSlice = 1:r.nSlices
    for nChannel = 1:r.nChannels
        obj.correctedMovies.slice(nSlice).channel(nChannel).fileName{movNum} = ...
            r.fileNames{nSlice, nChannel};
        obj.correctedMovies.slice(nSlice).channel(nChannel).size(movNum,:) = ...
            r.sizes{nSlice, nChannel};
    end
end
obj.motionCorrectionDone(movNum) = true;
scanImageMetadata = r.meta;
end


function out = iif(cond, a, b)
if cond; out = a; else; out = b; end
end


function movFileName = defaultNamingFunction(acqName, nSlice, nChannel, movNum)
movFileName = sprintf('%s_Slice%02.0f_Channel%02.0f_File%03.0f.tif', ...
    acqName, nSlice, nChannel, movNum);
end
