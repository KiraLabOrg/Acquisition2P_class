function result = processMotionCorrectMovieParallel(config, movNum)
% processMotionCorrectMovieParallel processes one movie on a parallel worker.
%
% This function is called by Acquisition2P.motionCorrect through PARFEVAL.
% It uses a worker-local Acquisition2P object, writes corrected TIFF files
% directly to disk, and returns only compact metadata needed by the client.

result = struct;
result.movNum = movNum;
result.success = false;
result.errorReport = '';
result.shifts = [];
result.derivedData = [];
result.correctedMovies = struct;
result.scanImageMetadata = [];

try
    localObj = createWorkerAcquisition(config);

    fprintf('\nWorker loading Movie #%03d of #%03d\n', ...
        movNum, config.nMovies);
    [mov, scanImageMetadata] = localObj.readRaw(movNum, 'single');

    if localObj.binFactor > 1
        mov = binSpatial(mov, localObj.binFactor);
    end

    fprintf('Worker line-shift correcting Movie #%03d of #%03d\n', ...
        movNum, config.nMovies);
    mov = correctLineShift(mov);

    try
        [movStruct, nSlices, nChannels] = ...
            parseScanimageTiff(mov, scanImageMetadata, movNum);
    catch ME
        cause = MException('processMotionCorrectMovieParallel:ParseFailed', ...
            'parseScanimageTiff failed for movie %03d.', movNum);
        cause = addCause(cause, ME);
        throw(cause);
    end
    clear mov

    fprintf('Worker identifying motion for Movie #%03d of #%03d\n', ...
        movNum, config.nMovies);
    localObj.motionCorrectionFunction(...
        localObj, movStruct, scanImageMetadata, movNum, 'identify');

    fprintf('Worker applying motion correction for Movie #%03d of #%03d\n', ...
        movNum, config.nMovies);
    movStruct = localObj.motionCorrectionFunction(...
        localObj, movStruct, scanImageMetadata, movNum, 'apply');

    correctedMovies = struct;
    for nSlice = 1:nSlices
        for nChannel = 1:nChannels
            movFileName = makeMovieFileName(...
                config.namingFunction, config.acqName, ...
                nSlice, nChannel, movNum);

            fprintf(['Worker writing Movie #%03d of #%03d, ', ...
                'Slice %02d, Channel %02d\n'], ...
                movNum, config.nMovies, nSlice, nChannel);

            writeTiffWithRetry(...
                movStruct.slice(nSlice).channel(nChannel).mov, ...
                movFileName, config.writeDir, ...
                config.maxWriteAttempts, ...
                config.writeRetryPauseSeconds);

            correctedMovies.slice(nSlice).channel(nChannel).fileName = ...
                fullfile(config.writeDir, movFileName);
            correctedMovies.slice(nSlice).channel(nChannel).size = ...
                size(movStruct.slice(nSlice).channel(nChannel).mov);
        end
    end

    result.shifts = localObj.shifts(movNum);
    result.derivedData = localObj.derivedData(movNum);
    result.correctedMovies = correctedMovies;
    result.scanImageMetadata = scanImageMetadata;
    result.success = true;

catch ME
    result.errorReport = getReport(ME, 'extended', 'hyperlinks', 'off');
end
end

function localObj = createWorkerAcquisition(config)
% Create a minimal worker-local handle object without sharing client state.

warningState = warning;
warning('off', 'all');
localObj = Acquisition2P;
warning(warningState);

localObj.acqName = config.acqName;
localObj.defaultDir = config.writeDir;
localObj.Movies = config.Movies;
localObj.binFactor = config.binFactor;
localObj.motionRefChannel = config.motionRefChannel;
localObj.motionRefMovNum = config.motionRefMovNum;
localObj.motionRefImage = config.motionRefImage;
localObj.motionCorrectionFunction = config.motionCorrectionFunction;
localObj.motionCorrectionDone = false(1, numel(config.Movies));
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
    error('processMotionCorrectMovieParallel:InvalidMovieFileName', ...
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

cause = MException('processMotionCorrectMovieParallel:TiffWriteFailed', ...
    'Failed to write %s after %d attempts.', ...
    fullfile(writeDir, movFileName), maxAttempts);
if ~isempty(lastError)
    cause = addCause(cause, lastError);
end
throw(cause);
end
