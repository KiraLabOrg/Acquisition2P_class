function runMotionCorrectionParallelLocal
% runMotionCorrectionParallelLocal
% Create or load Acquisition2P objects by mouse, date, and FOV, then run
% file-level parallel motion correction for each acquisition.
%
% Required updated files:
%   @Acquisition2P/motionCorrect.m
%   lucasKanade_plus_nonrigid.m
%   processMotionCorrectMovieParallel.m
%
% Important:
%   Acquisitions are processed one at a time. Within each acquisition,
%   multiple movie files are processed in parallel. This limits RAM use.

%% User settings

% Folder containing the saved Acquisition2P MAT files.
root = '\\psy-chaos\kiralab\Lab\Imaging\BatchAcqObj\';

% Specify mice and dates here.
mouse_set = [33];
date_set  = [260710];

% Specify FOV acquisition names for each date in date_set.
% Each entry of acq_set corresponds to the date at the same position.
acq_set = {{'FOV1_00001'}};

% Example with multiple dates:
% mouse_set = [33];
% date_set  = [260710, 260711];
% acq_set = { ...
%     {'FOV1_00001', 'FOV2_00001'}, ... % 260710
%     {'FOV1_00001'}  ...               % 260711
%     };

% Use exactly eight process workers. Each worker can process one movie file.
% This allows up to eight movie files to be processed simultaneously.
numWorkers = 8;
maxParallelFiles = numWorkers;

% Movies to process within each acquisition.
% Leave empty to process all movies. Completed movies are skipped.
% Examples:
%   movieOrder = [];
%   movieOrder = 1:10;
%   movieOrder = [1, 4, 7];
movieOrder = [];

% Output directory override.
% Leave empty to use fullfile(obj.defaultDir, 'Corrected') for each FOV.
writeDir = '';

% Run createAcq before loading each acquisition object.
% Set false when all BatchAcqObj MAT files already exist and should only
% be loaded.
runCreateAcq = true;

% Leave the process-based parallel pool open after completion.
closePoolWhenFinished = false;

% Stop immediately if one acquisition fails. When false, report the error
% and continue to the next acquisition.
stopOnError = true;

%% Validate settings and installation

if numel(acq_set) ~= numel(date_set)
    error('runMotionCorrectionParallelLocal:AcqSetSizeMismatch', ...
        ['acq_set must contain one cell entry for each date in date_set. ', ...
         'date_set contains %d date(s), whereas acq_set contains %d entry or entries.'], ...
        numel(date_set), numel(acq_set));
end

if isempty(mouse_set) || isempty(date_set)
    error('runMotionCorrectionParallelLocal:EmptySessionSet', ...
        'mouse_set and date_set must not be empty.');
end

if ~isnumeric(maxParallelFiles) || ~isscalar(maxParallelFiles) || ...
        ~isfinite(maxParallelFiles) || maxParallelFiles < 2 || ...
        maxParallelFiles ~= floor(maxParallelFiles)
    error('runMotionCorrectionParallelLocal:InvalidParallelFileCount', ...
        'maxParallelFiles must be an integer of 2 or greater.');
end

if ~license('test', 'Distrib_Computing_Toolbox')
    error('runMotionCorrectionParallelLocal:NoParallelToolbox', ...
        'Parallel Computing Toolbox is required.');
end

requiredFunctions = {
    'createAcq'
    'lucasKanade_plus_nonrigid'
    'processMotionCorrectMovieParallel'
    };

for functionIndex = 1:numel(requiredFunctions)
    functionName = requiredFunctions{functionIndex};
    if exist(functionName, 'file') ~= 2
        error('runMotionCorrectionParallelLocal:MissingFunction', ...
            '%s.m was not found on the MATLAB path.', functionName);
    end
end

%% Build the acquisition-name list

acquisitionNames = {};
acquisitionInfo = struct('mouseNum', {}, 'dateNum', {}, 'fovName', {});

for mouseIndex = 1:numel(mouse_set)
    mouseNum = mouse_set(mouseIndex);
    initials = determineInitials(mouseNum);

    for dateIndex = 1:numel(date_set)
        dateNum = date_set(dateIndex);
        fovSet = acq_set{dateIndex};

        if ischar(fovSet) || (isstring(fovSet) && isscalar(fovSet))
            fovSet = {char(fovSet)};
        end

        if ~iscell(fovSet) || isempty(fovSet)
            error('runMotionCorrectionParallelLocal:InvalidAcqSet', ...
                'acq_set{%d} must be a nonempty cell array of FOV names.', ...
                dateIndex);
        end

        for fovIndex = 1:numel(fovSet)
            fovName = char(fovSet{fovIndex});
            acqName = sprintf('%s%03d_%d_%s', ...
                initials, mouseNum, dateNum, fovName);

            acquisitionNames{end+1} = acqName; %#ok<AGROW>
            acquisitionInfo(end+1).mouseNum = mouseNum; %#ok<AGROW>
            acquisitionInfo(end).dateNum = dateNum;
            acquisitionInfo(end).fovName = fovName;
        end
    end
end

fprintf('\nAcquisitions to process: %d\n', numel(acquisitionNames));
for acquisitionIndex = 1:numel(acquisitionNames)
    fprintf('  %2d. %s\n', acquisitionIndex, acquisitionNames{acquisitionIndex});
end

%% Start or recreate an eight-worker process pool

pool = gcp('nocreate');

% A thread-based pool is not used for this pipeline. Also recreate an
% existing process pool when its worker count is not exactly eight.
if ~isempty(pool)
    isThreadPool = isa(pool, 'parallel.ThreadPool');
    wrongWorkerCount = pool.NumWorkers ~= numWorkers;

    if isThreadPool || wrongWorkerCount
        if isThreadPool
            fprintf('\nClosing the existing thread-based pool.\n');
        else
            fprintf(['\nClosing the existing process pool with %d workers ', ...
                     'and recreating it with %d workers.\n'], ...
                pool.NumWorkers, numWorkers);
        end

        delete(pool);
        pool = [];
    end
end

if isempty(pool)
    fprintf('\nStarting a process pool with %d workers.\n', numWorkers);
    pool = parpool('Processes', numWorkers);
else
    fprintf('\nUsing the existing process pool with %d workers.\n', ...
        pool.NumWorkers);
end

if pool.NumWorkers ~= numWorkers
    error('runMotionCorrectionParallelLocal:IncorrectPoolSize', ...
        'The parallel pool has %d workers instead of the requested %d.', ...
        pool.NumWorkers, numWorkers);
end

%% Process acquisitions sequentially

failedAcquisitions = {};

for acquisitionIndex = 1:numel(acquisitionNames)
    acqName = acquisitionNames{acquisitionIndex};
    info = acquisitionInfo(acquisitionIndex);

    fprintf('\n============================================================\n');
    fprintf('Acquisition %d of %d: %s\n', ...
        acquisitionIndex, numel(acquisitionNames), acqName);
    fprintf('Mouse: %d | Date: %d | FOV: %s\n', ...
        info.mouseNum, info.dateNum, info.fovName);
    fprintf('============================================================\n');

    try
        if runCreateAcq
            createAcq(info.mouseNum, info.dateNum, '', '', ...
                'FOV_name', info.fovName);
        end

        matFile = fullfile(root, [acqName, '.mat']);
        if exist(matFile, 'file') ~= 2
            error('runMotionCorrectionParallelLocal:MissingAcquisitionFile', ...
                'Acquisition file was not found: %s', matFile);
        end

        loadedData = load(matFile, acqName);
        if ~isfield(loadedData, acqName)
            error('runMotionCorrectionParallelLocal:MissingAcquisitionVariable', ...
                'Variable %s was not found in %s.', acqName, matFile);
        end

        obj = loadedData.(acqName);
        if ~isa(obj, 'Acquisition2P')
            error('runMotionCorrectionParallelLocal:InvalidAcquisitionObject', ...
                'Variable %s is not an Acquisition2P object.', acqName);
        end

        obj.motionCorrectionFunction = @lucasKanade_plus_nonrigid;

        fprintf('Number of raw movie files: %d\n', numel(obj.Movies));
        fprintf('Maximum parallel files:    %d\n', maxParallelFiles);

        if isempty(writeDir)
            outputDirForDisplay = fullfile(obj.defaultDir, 'Corrected');
        else
            outputDirForDisplay = writeDir;
        end
        fprintf('Output directory:          %s\n\n', outputDirForDisplay);

        obj.motionCorrect( ...
            writeDir, ...
            movieOrder, ...
            [], ... % Use obj.motionCorrectionFunction
            [], ... % Use the default output-file naming function
            'MaxParallelFiles', maxParallelFiles);

        fprintf('\nFinished acquisition: %s\n', acqName);

    catch ME
        failedAcquisitions{end+1} = acqName; %#ok<AGROW>
        warning('runMotionCorrectionParallelLocal:AcquisitionFailed', ...
            'Acquisition %s failed:\n%s', ...
            acqName, getReport(ME, 'extended', 'hyperlinks', 'off'));

        if stopOnError
            if closePoolWhenFinished
                poolToClose = gcp('nocreate');
                if ~isempty(poolToClose)
                    delete(poolToClose);
                end
            end
            rethrow(ME);
        end
    end
end

%% Final report

fprintf('\n============================================================\n');
fprintf('Parallel motion-correction run finished.\n');

if isempty(failedAcquisitions)
    fprintf('All %d acquisition(s) completed without a reported error.\n', ...
        numel(acquisitionNames));
else
    fprintf('Failed acquisition(s):\n');
    for failureIndex = 1:numel(failedAcquisitions)
        fprintf('  %s\n', failedAcquisitions{failureIndex});
    end
end
fprintf('============================================================\n');

if closePoolWhenFinished
    pool = gcp('nocreate');
    if ~isempty(pool)
        delete(pool);
    end
end

end

function initials = determineInitials(mouseNum)
% Use the same initials rule as createAcq when available.

if exist('getInitialsKL', 'file') == 2
    initials = getInitialsKL(mouseNum);
else
    initials = 'KL';
    warning('runMotionCorrectionParallelLocal:InitialsFallback', ...
        ['getInitialsKL.m was not found. Using initials ''KL'' for mouse %d. ', ...
         'Edit determineInitials if this acquisition uses different initials.'], ...
        mouseNum);
end

if isstring(initials) && isscalar(initials)
    initials = char(initials);
end

if ~ischar(initials) || isempty(initials)
    error('runMotionCorrectionParallelLocal:InvalidInitials', ...
        'Could not determine valid initials for mouse %d.', mouseNum);
end
end
