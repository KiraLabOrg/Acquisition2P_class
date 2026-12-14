function motionCorrect(obj, writeDir, movieOrder, motionCorrectionFunction, namingFunction, varargin)
% motionCorrect manages motion correction for an Acquisition2P object.
%
% Serial use, unchanged from the previous interface:
%   obj.motionCorrect(writeDir, movieOrder, motionCorrectionFunction, namingFunction)
%
% File-level parallel processing with a RAM-aware concurrency limit:
%   obj.motionCorrect(writeDir, movieOrder, motionCorrectionFunction, ...
%       namingFunction, 'MaxParallelFiles', 2)
%
% MaxParallelFiles specifies how many movie files may be processed at the
% same time. A value of 1 uses the original serial processing behavior.
%
% Parallel file processing is currently supported for:
%   @lucasKanade_plus_nonrigid
%
% The reference movie is always processed first on the client. Remaining
% movies are processed independently on parallel workers. Workers write
% their own TIFF files, then return only shifts, mean-reference images, and
% output-file information. The client merges these results into obj and
% saves obj after every completed movie.
%
% On Unix systems, the legacy Acquisition Job Processor object can still be
% supplied as the first optional input, before name-value inputs.

%% Optional inputs
[ajp, maxParallelFiles] = parseOptionalInputs(varargin{:});

%% Motion-correction function
if nargin < 4
    motionCorrectionFunction = [];
end

if nargin < 5 || isempty(namingFunction)
    % Keep this empty so the parallel worker can use its own local default
    % naming function. Local-function handles should not be sent to workers.
    namingFunction = [];
end

if isempty(motionCorrectionFunction) && isempty(obj.motionCorrectionFunction)
    error('motionCorrect:MissingFunction', ...
        'A motion-correction function was not provided or stored in the acquisition object.');
elseif isempty(motionCorrectionFunction)
    motionCorrectionFunction = obj.motionCorrectionFunction;
else
    obj.motionCorrectionFunction = motionCorrectionFunction;
end

motionCorrectionFunctionName = func2str(motionCorrectionFunction);
fprintf('\nMotion-correction function: %s\n', motionCorrectionFunctionName);

if maxParallelFiles > 1 && ...
        ~strcmp(motionCorrectionFunctionName, 'lucasKanade_plus_nonrigid')
    error('motionCorrect:UnsupportedParallelFunction', ...
        ['File-level parallel processing is currently implemented only for ', ...
         '@lucasKanade_plus_nonrigid. Use MaxParallelFiles = 1 for %s.'], ...
        motionCorrectionFunctionName);
end

%% Validate acquisition and output location
if isempty(obj.acqName)
    error('motionCorrect:MissingAcquisitionName', 'Acquisition name is unspecified.');
end

if nargin < 2 || isempty(writeDir)
    if isempty(obj.defaultDir)
        error('motionCorrect:MissingWriteDirectory', ...
            'Neither writeDir nor obj.defaultDir is specified.');
    end
    writeDir = fullfile(obj.defaultDir, 'Corrected');
end

if ~exist(writeDir, 'dir')
    mkdir(writeDir);
end

if isempty(obj.defaultDir)
    obj.defaultDir = writeDir;
end

nMovies = numel(obj.Movies);
if nMovies == 0
    error('motionCorrect:NoMovies', 'The acquisition contains no raw movie files.');
end

if isempty(obj.motionRefMovNum)
    if nMovies == 1
        obj.motionRefMovNum = 1;
    else
        error('motionCorrect:MissingReferenceMovie', ...
            'The motion-correction reference movie is not identified.');
    end
end

refMovNum = obj.motionRefMovNum;
if ~isscalar(refMovNum) || refMovNum < 1 || refMovNum > nMovies || ...
        refMovNum ~= floor(refMovNum)
    error('motionCorrect:InvalidReferenceMovie', ...
        'obj.motionRefMovNum must be an integer between 1 and %d.', nMovies);
end

% Ensure motionCorrectionDone can be indexed for every movie.
if isempty(obj.motionCorrectionDone)
    obj.motionCorrectionDone = false(1, nMovies);
else
    obj.motionCorrectionDone = logical(obj.motionCorrectionDone(:)');
    if numel(obj.motionCorrectionDone) < nMovies
        obj.motionCorrectionDone(end+1:nMovies) = false;
    elseif numel(obj.motionCorrectionDone) > nMovies
        obj.motionCorrectionDone = obj.motionCorrectionDone(1:nMovies);
    end
end

%% Determine movie order
if nargin < 3 || isempty(movieOrder)
    movieOrder = [refMovNum, setdiff(1:nMovies, refMovNum, 'stable')];
else
    movieOrder = movieOrder(:)';
    if any(~isfinite(movieOrder)) || any(movieOrder ~= floor(movieOrder)) || ...
            any(movieOrder < 1) || any(movieOrder > nMovies)
        error('motionCorrect:InvalidMovieOrder', ...
            'movieOrder must contain integer movie numbers from 1 to %d.', nMovies);
    end
    movieOrder = unique(movieOrder, 'stable');

    % If the reference is requested, always put it first.
    if ismember(refMovNum, movieOrder)
        movieOrder = [refMovNum, movieOrder(movieOrder ~= refMovNum)];
    end
end

if isempty(movieOrder)
    fprintf('No movies were requested for motion correction.\n');
    return
end

lastScanImageMetadata = [];

%% Serial processing
if maxParallelFiles == 1
    if isempty(obj.motionRefImage) && ~ismember(refMovNum, movieOrder)
        error('motionCorrect:ReferenceImageUnavailable', ...
            ['obj.motionRefImage is empty. Include reference movie %d in ', ...
             'movieOrder before processing other movies.'], refMovNum);
    end

    for movNum = movieOrder
        if obj.motionCorrectionDone(movNum) && ...
                ~(movNum == refMovNum && isempty(obj.motionRefImage))
            fprintf('\nSkipping motion correction:\n#%03d has already been motion-corrected.\n', movNum);
            continue
        end

        lastScanImageMetadata = processMovieSerial(...
            obj, writeDir, movNum, nMovies, namingFunction, ...
            motionCorrectionFunctionName);

        obj.motionCorrectionDone(movNum) = true;
        checkpointAcquisition(obj, ajp);
    end

%% File-level parallel processing
else
    % The reference movie creates obj.motionRefImage and must be completed
    % on the client before independent worker jobs begin.
    processReference = ismember(refMovNum, movieOrder) && ...
        (~obj.motionCorrectionDone(refMovNum) || isempty(obj.motionRefImage));

    if isempty(obj.motionRefImage) && ~ismember(refMovNum, movieOrder)
        error('motionCorrect:ReferenceImageUnavailable', ...
            ['obj.motionRefImage is empty. Include reference movie %d in ', ...
             'movieOrder before parallel processing.'], refMovNum);
    end

    if processReference
        fprintf('\nProcessing reference movie %03d serially before starting file-level parallel processing.\n', ...
            refMovNum);

        lastScanImageMetadata = processMovieSerial(...
            obj, writeDir, refMovNum, nMovies, namingFunction, ...
            motionCorrectionFunctionName);

        obj.motionCorrectionDone(refMovNum) = true;
        checkpointAcquisition(obj, ajp);
    elseif obj.motionCorrectionDone(refMovNum)
        fprintf('\nReference movie %03d has already been processed.\n', refMovNum);
    end

    parallelMovieOrder = movieOrder(movieOrder ~= refMovNum);
    parallelMovieOrder = parallelMovieOrder(...
        ~obj.motionCorrectionDone(parallelMovieOrder));

    skippedMovieOrder = movieOrder(movieOrder ~= refMovNum);
    skippedMovieOrder = skippedMovieOrder(...
        obj.motionCorrectionDone(skippedMovieOrder));
    for movNum = skippedMovieOrder
        fprintf('\nSkipping motion correction:\n#%03d has already been motion-corrected.\n', movNum);
    end

    if ~isempty(parallelMovieOrder)
        config = buildParallelConfig(...
            obj, writeDir, namingFunction, motionCorrectionFunction);

        [lastParallelMetadata, failedMovies] = processParallelQueue(...
            obj, config, parallelMovieOrder, maxParallelFiles, ajp);

        if ~isempty(lastParallelMetadata)
            lastScanImageMetadata = lastParallelMetadata;
        end

        if ~isempty(failedMovies)
            warning('motionCorrect:ParallelMovieFailures', ...
                'Motion correction failed for movie file(s): %s', ...
                strtrim(sprintf('%d ', failedMovies)));
        end
    end
end

%% Finalize acquisition when all movies are complete
if all(obj.motionCorrectionDone)
    if ~isempty(lastScanImageMetadata)
        obj.metaDataSI = lastScanImageMetadata;
    end

    saveCompletedAcquisition(obj);
    fprintf('\nMotion Correction Completed!\n');
end
end

function scanImageMetadata = processMovieSerial(...
        obj, writeDir, movNum, nMovies, namingFunction, ...
        motionCorrectionFunctionName)
% Process one movie on the client and update obj directly.

fprintf('\nLoading Movie #%03d of #%03d\n', movNum, nMovies);
[mov, scanImageMetadata] = obj.readRaw(movNum, 'single');

if obj.binFactor > 1
    mov = binSpatial(mov, obj.binFactor);
end

fprintf('Line Shift Correcting Movie #%03d of #%03d\n', movNum, nMovies);
mov = correctLineShift(mov);

try
    [movStruct, nSlices, nChannels] = ...
        parseScanimageTiff(mov, scanImageMetadata, movNum);
catch ME
    cause = MException('motionCorrect:ParseScanImageTiffFailed', ...
        'parseScanimageTiff failed for movie %03d.', movNum);
    cause = addCause(cause, ME);
    throw(cause);
end
clear mov

fprintf('Identifying Motion Correction for Movie #%03d of #%03d\n', movNum, nMovies);
obj.motionCorrectionFunction(obj, movStruct, scanImageMetadata, movNum, 'identify');

fprintf('Applying Motion Correction for Movie #%03d of #%03d\n', movNum, nMovies);
if strcmp(motionCorrectionFunctionName, 'withinFile_fullFrame_fft')
    [obj, movStruct] = obj.motionCorrectionFunction(...
        obj, movStruct, scanImageMetadata, movNum, 'apply');
else
    movStruct = obj.motionCorrectionFunction(...
        obj, movStruct, scanImageMetadata, movNum, 'apply');
end

for nSlice = 1:nSlices
    for nChannel = 1:nChannels
        movFileName = makeMovieFileName(...
            namingFunction, obj.acqName, nSlice, nChannel, movNum);

        obj.correctedMovies.slice(nSlice).channel(nChannel).fileName{movNum} = ...
            fullfile(writeDir, movFileName);
        obj.correctedMovies.slice(nSlice).channel(nChannel).size(movNum, :) = ...
            size(movStruct.slice(nSlice).channel(nChannel).mov);

        fprintf('Writing Movie #%03d of #%03d, Slice %02d, Channel %02d\n', ...
            movNum, nMovies, nSlice, nChannel);
        writeTiffWithRetry(...
            movStruct.slice(nSlice).channel(nChannel).mov, ...
            movFileName, writeDir, 10, 60);
    end
end
end

function config = buildParallelConfig(...
        obj, writeDir, namingFunction, motionCorrectionFunction)
% Build a lightweight, read-only configuration structure for workers.

config = struct;
config.Movies = obj.Movies;
config.binFactor = obj.binFactor;
config.motionRefChannel = obj.motionRefChannel;
config.motionRefMovNum = obj.motionRefMovNum;
config.motionRefImage = obj.motionRefImage;
config.acqName = obj.acqName;
config.writeDir = writeDir;
config.namingFunction = namingFunction;
config.motionCorrectionFunction = motionCorrectionFunction;
config.nMovies = numel(obj.Movies);
config.maxWriteAttempts = 10;
config.writeRetryPauseSeconds = 60;
end

function [lastMetadata, failedMovies] = processParallelQueue(...
        obj, config, movieOrder, maxParallelFiles, ajp)
% Submit only a bounded number of files at once to limit RAM use.

lastMetadata = [];
failedMovies = [];

pool = gcp('nocreate');
if isempty(pool)
    pool = parpool('Processes', min(maxParallelFiles, numel(movieOrder)));
end

maxActiveFiles = min([maxParallelFiles, pool.NumWorkers, numel(movieOrder)]);
fprintf('\nProcessing up to %d movie file(s) simultaneously using %d worker(s).\n', ...
    maxActiveFiles, pool.NumWorkers);

futures = parallel.FevalFuture.empty(0, 1);
futureMovieNumbers = zeros(0, 1);
nextMovieIndex = 1;

while nextMovieIndex <= numel(movieOrder) || ~isempty(futures)
    while nextMovieIndex <= numel(movieOrder) && ...
            numel(futures) < maxActiveFiles
        movNum = movieOrder(nextMovieIndex);
        fprintf('Submitting Movie #%03d for parallel motion correction.\n', movNum);

        futures(end+1, 1) = parfeval(...
            pool, @processMotionCorrectMovieParallel, 1, config, movNum);
        futureMovieNumbers(end+1, 1) = movNum;
        nextMovieIndex = nextMovieIndex + 1;
    end

    try
        [completedIndex, result] = fetchNext(futures);
    catch ME
        cancel(futures);
        rethrow(ME);
    end

    completedMovie = futureMovieNumbers(completedIndex);
    futures(completedIndex) = [];
    futureMovieNumbers(completedIndex) = [];

    if result.success
        mergeParallelResult(obj, result);
        obj.motionCorrectionDone(completedMovie) = true;
        lastMetadata = result.scanImageMetadata;
        checkpointAcquisition(obj, ajp);
        fprintf('Completed Movie #%03d.\n', completedMovie);
    else
        failedMovies(end+1) = completedMovie; %#ok<AGROW>
        warning('motionCorrect:ParallelMovieFailed', ...
            'Movie #%03d failed:\n%s', completedMovie, result.errorReport);
    end
end
end

function mergeParallelResult(obj, result)
% Merge a compact worker result into the client-side handle object.

movNum = result.movNum;
obj.shifts(movNum) = result.shifts;
obj.derivedData(movNum) = result.derivedData;

for nSlice = 1:numel(result.correctedMovies.slice)
    for nChannel = 1:numel(result.correctedMovies.slice(nSlice).channel)
        outputInfo = result.correctedMovies.slice(nSlice).channel(nChannel);

        obj.correctedMovies.slice(nSlice).channel(nChannel).fileName{movNum} = ...
            outputInfo.fileName;
        obj.correctedMovies.slice(nSlice).channel(nChannel).size(movNum, :) = ...
            outputInfo.size;
    end
end

obj.metaDataSI = result.scanImageMetadata;
end

function checkpointAcquisition(obj, ajp)
% Save after each completed file so interrupted processing can resume.

if isunix && ~isempty(ajp)
    ajp.saveCurrentAcq;
else
    obj.save;
end
end

function saveCompletedAcquisition(obj)
% Save the completed acquisition using its acquisition name as the variable.

if verLessThan('matlab', 'R2014a')
    acqVarName = genvarname(obj.acqName); %#ok<DEPGENAM>
else
    acqVarName = matlab.lang.makeValidName(obj.acqName);
end

eval([acqVarName ' = obj;']);
save(fullfile(obj.defaultDir, acqVarName), acqVarName);
end

function movFileName = makeMovieFileName(...
        namingFunction, acqName, nSlice, nChannel, movNum)
% Use the caller's naming function or the original default format.

if isempty(namingFunction)
    movFileName = sprintf('%s_Slice%02d_Channel%02d_File%03d.tif', ...
        acqName, nSlice, nChannel, movNum);
else
    movFileName = feval(...
        namingFunction, acqName, nSlice, nChannel, movNum);
end

if isstring(movFileName) && isscalar(movFileName)
    movFileName = char(movFileName);
end
if ~ischar(movFileName) || isempty(movFileName)
    error('motionCorrect:InvalidMovieFileName', ...
        'The naming function must return a nonempty character vector or string scalar.');
end
end

function writeTiffWithRetry(...
        movie, movFileName, writeDir, maxAttempts, retryPauseSeconds)
% Retry intermittent disk or network write failures.

lastError = [];
for attempt = 1:maxAttempts
    try
        tiffWrite(movie, movFileName, writeDir, 'int16');
        return
    catch ME
        lastError = ME;
        fprintf('tiffWrite error for %s, attempt %d of %d.\n', ...
            movFileName, attempt, maxAttempts);
        if attempt < maxAttempts
            pause(retryPauseSeconds);
        end
    end
end

cause = MException('motionCorrect:TiffWriteFailed', ...
    'Failed to write %s after %d attempts.', ...
    fullfile(writeDir, movFileName), maxAttempts);
if ~isempty(lastError)
    cause = addCause(cause, lastError);
end
throw(cause);
end

function [ajp, maxParallelFiles] = parseOptionalInputs(varargin)
% Preserve the legacy Unix AJP input and parse new name-value options.

ajp = [];
args = varargin;

% Legacy calls supplied one non-name-value AJP object first on Unix.
if isunix && mod(numel(args), 2) == 1
    ajp = args{1};
    args(1) = [];
end

parser = inputParser;
parser.FunctionName = 'Acquisition2P.motionCorrect';
addParameter(parser, 'MaxParallelFiles', 1, ...
    @(x) isnumeric(x) && isscalar(x) && isfinite(x) && ...
         x >= 1 && x == floor(x));
parse(parser, args{:});

maxParallelFiles = double(parser.Results.MaxParallelFiles);
end
