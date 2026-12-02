function [report_csv,summary_csv] = analyze_eprime( ...
	eprime_csv,fmri_dcm,out_dir,timeoverride,renumoverride)

% timeoverride = 1 to continue even if eprime and dicom timestamps aren't
% close enough. Otherwise supply timeoverride = 0.
%
% renumoverride = 1 to allow renumbering trials if they are not 1:160. This
% would happen if eprime.txt files from multiple runs (in/out of scanner)
% were concatenated. Otherwise supply renumoverride = 0.


%% Setup

% We know this and we don't care. We know what the modified varnames are
% and they are being used in the code
warning('off','MATLAB:table:ModifiedAndSavedVarnames');

% Turn off autodetecting duration/datetime types for reading some
% dates/times
opts = detectImportOptions(eprime_csv);
opts = setvartype(opts,{'SessionTime','SessionStartDateTimeUtc'},'char');

% Load the edat
fprintf('Eprime file: %s\n',eprime_csv);
Efull = readtable(eprime_csv,opts);

% Actual card trials are the 'Bet' subset. NOTE we assume they are
% correctly sorted (time order) already. This relies on the original
% eprime.txt file being in time order (which it is) and the trials not
% getting re-sorted by the regex stuff in eprime_to_csv.py.
Ebet = Efull(strcmp(Efull.Procedure,'Bet'),:);

% Initialize output data
Ebet.RT = Ebet.GameScreen_RT;
Ebet.RT(Ebet.RT==0) = nan;
Ebet.Outcome(strcmp(Ebet.Outcome,'?')) = {''};
Ebet.Trial = (1:height(Ebet))';
Ebet.Run = nan(height(Ebet),1);
Ebet.TrialType(:) = {' '};
Ebet.NoResponse = 1 * cellfun(@isempty,Ebet.ChosenColor);
Ebet.Switch(:) = {' '};
Ebet.WinSwitch(:) = {' '};
Ebet.WinStay(:) = {' '};
Ebet.LoseSwitch(:) = {' '};
Ebet.LoseStay(:) = {' '};
Ebet.ProbabilisticLoss(:) = nan(height(Ebet),1);
Ebet.SubOptimalDeckLoss(:) = nan(height(Ebet),1);

% We should have exactly 160 trials (4 runs, 40 trials each)
if height(Ebet) ~= 160
	error('Expected 160 trials but found %d',height(Ebet))
end

% If trials aren't numbered 1:160, we have a concatenated eprime.txt and
% need to renumber
renumberflag = 0;
if ~all(Ebet.Play_Sample==[1:160]')
	if renumoverride==1
		warning('Inconsistent trial numbering found - renumbering')
		Ebet.Play_Sample = [1:160]';
		renumberflag = 1;
	else
		error('Inconsistent trial numbering found')
	end
end

% Label FMRI sections (four runs) and verify.
Ebet.Run(Ebet.Play_Sample>=  1 & Ebet.Play_Sample<= 40) = 1;
Ebet.Run(Ebet.Play_Sample>= 41 & Ebet.Play_Sample<= 80) = 2;
Ebet.Run(Ebet.Play_Sample>= 81 & Ebet.Play_Sample<=120) = 3;
Ebet.Run(Ebet.Play_Sample>=121 & Ebet.Play_Sample<=160) = 4;

if ...
		(sum(Ebet.Run==1)~=40) || ...
		(sum(Ebet.Run==2)~=40) || ...
		(sum(Ebet.Run==3)~=40) || ...
		(sum(Ebet.Run==4)~=40)
	error('Found other than 40 trials per run: %d %d %d %d', ...
		sum(Ebet.Run==1),sum(Ebet.Run==2),sum(Ebet.Run==3),sum(Ebet.Run==4) );
end


%% Get date and time from the eprime and DICOM to verify eprime/fmri match
if isempty(fmri_dcm)
	
	warning('No fMRI DICOM provided - skipping eprime date/time check')
	
else
	
	eprime_date = unique(Efull.SessionDate(cellfun(@(x) ~isempty(x),Efull.SessionDate)));
	if numel(eprime_date)==0
		error('Failed to find SessionDate in eprime csv')
	elseif numel(eprime_date)>1
		error('Found multiple SessionDate in eprime csv')
	end
	eprime_time = unique(Efull.SessionTime(cellfun(@(x) ~isempty(x),Efull.SessionTime)));
	if numel(eprime_time)==0
		error('Failed to find SessionTime in eprime csv')
	elseif numel(eprime_time)>1
		if renumberflag==0
			error('Found multiple SessionTime in eprime csv')
		else
			warning('Multiple SessionTime in eprime csv (expected with renumbering)')
		end
	end
	eprime_datetime = datetime([eprime_date{1} ' ' eprime_time{1}], ...
		'InputFormat','MM-dd-yyyy HH:mm:ss');
	
	dcm = dicominfo(fmri_dcm);
	dcm_datetime = datetime([dcm.ContentDate dcm.ContentTime], ...
		'InputFormat','yyyyMMddHHmmss.SS');
	
	fprintf('Date and time for\n  Eprime: %s\n   DICOM: %s\n', ...
		eprime_datetime, dcm_datetime);
	
	if minutes(dcm_datetime - eprime_datetime) < 0
		if timeoverride==0
			error('FMRI acquisition began before Eprime')
		else
			warning('FMRI acquisition began before Eprime')
		end
	elseif minutes(dcm_datetime - eprime_datetime) > 60
		if timeoverride==0
			error('FMRI acquisition began more than an hour after Eprime')
		else
			warning('FMRI acquisition began more than an hour after Eprime')
		end
	elseif minutes(dcm_datetime - eprime_datetime) > 10
		warning('FMRI acquisition began more than 10 minutes after Eprime')
	end
	
end


%% fMRI timing offsets
% Get our fMRI timing offsets from MainTask entries. If WaitForScanner_RESP
% not recorded, we have an old format of the eprime task and have to make
% some assumptions, namely the first three WaitForScanner_OffsetTime
% correspond to the first fMRI volume of the NEXT run, and for the first
% fMRI run we impute the expected 6 sec delay (approximate, but accurate
% enough). Otherwise we can just grab the offset times directly.
%
% Available times (with example) are
%  T1_TrialStart  T2_Response  T2b_CardFlipOnset  T3_FeedbackOnset  T4_FeedbackOffset  T5_TrialEnd
%          39209        40600              42659             42792              43809        44709
%
% Setup for cue/feedback events was 0-duration events at
%    T1_TrialStart_fMRIsec (Cue) 
%    T3_FeedbackOnset_fMRIsec (Feedback)
% 
% We want T1_TrialStart and T4_FeedbackOffset to delimit the event for a
% singletask design

Emain = Efull(strcmp(Efull.Procedure,'MainTask'),:);
offsets = sort(Emain.WaitForScanner_OffsetTime);

if ~ismember('WaitForScanner_RESP',Emain.Properties.VariableNames)
	fprintf('Old format eprime detected - reassigning offsets accordingly\n');
	offsets(2:4) = offsets(1:3);
	offsets(1) = min(Ebet.T1_TrialStart(Ebet.Run==1)) - 6000;
end

for r = [1 2 3 4]
	Ebet.Offset_fMRI(Ebet.Run==r) = offsets(r);
	Ebet.T1_TrialStart_fMRIsec(Ebet.Run==r) = ...
		(Ebet.T1_TrialStart(Ebet.Run==r) - offsets(r)) / 1000;
	Ebet.T2b_CardFlipOnset_fMRIsec(Ebet.Run==r) = ...
		(Ebet.T2b_CardFlipOnset(Ebet.Run==r) - offsets(r)) / 1000;
	Ebet.T3_FeedbackOnset_fMRIsec(Ebet.Run==r) = ...
		(Ebet.T3_FeedbackOnset(Ebet.Run==r) - offsets(r)) / 1000;
	Ebet.T4_FeedbackOffset_fMRIsec(Ebet.Run==r) = ...
		(Ebet.T4_FeedbackOffset(Ebet.Run==r) - offsets(r)) / 1000;
	fprintf('Run %d first TrialStart: %0.2f sec\n', ...
		r,min(Ebet.T1_TrialStart_fMRIsec(Ebet.Run==r)));
end


%% Drop non-response trials temporarily to facilitate some computations
keeps = Ebet.NoResponse==0;
Ebet.TrialType(~keeps) = {'NoResponse'};
origE = Ebet;
Ebet = Ebet(keeps,:);


%% Loss types
Ebet.ProbabilisticLoss = strcmp(Ebet.Outcome,'Lose') & ...
	ismember(Ebet.ChosenProb,{'Deck80','Deck90'});
Ebet.SubOptimalDeckLoss = strcmp(Ebet.Outcome,'Lose') & ...
	ismember(Ebet.ChosenProb,{'Deck10','Deck20','Deck40','Deck50'});


%% Switch/stay
% The trial AFTER the win where they gave the switched response is the
% win-switch trial.
%
% We need to account for the breaks between runs - don't count across runs
for r = [1 2 3 4]
	inds = find(Ebet.Run==r);
	
	Ebet.TrialType{inds(1)} = 'InitialTrial';
	
	for h = 2:length(inds)
		if strcmp(Ebet.ChosenColor{inds(h)},Ebet.ChosenColor{inds(h)-1})
			Ebet.Switch{inds(h)} = 'Stay';
		else
			Ebet.Switch{inds(h)} = 'Switch';
		end
	end
	
	for h = 2:length(inds)
		if strcmp(Ebet.Outcome{inds(h)-1},'Win') & strcmp(Ebet.Switch{inds(h)},'Switch')
			Ebet.WinSwitch{inds(h)} = 'WinSwitch';
			Ebet.TrialType{inds(h)} = 'WinSwitch';
		end
		if strcmp(Ebet.Outcome{inds(h)-1},'Win') & strcmp(Ebet.Switch{inds(h)},'Stay')
			Ebet.WinStay{inds(h)} = 'WinStay';
			Ebet.TrialType{inds(h)} = 'WinStay';
		end
		if strcmp(Ebet.Outcome{inds(h)-1},'Lose') & strcmp(Ebet.Switch{inds(h)},'Switch')
			Ebet.LoseSwitch{inds(h)} = 'LoseSwitch';
			Ebet.TrialType{inds(h)} = 'LoseSwitch';
		end
		if strcmp(Ebet.Outcome{inds(h)-1},'Lose') & strcmp(Ebet.Switch{inds(h)},'Stay')
			Ebet.LoseStay{inds(h)} = 'LoseStay';
			Ebet.TrialType{inds(h)} = 'LoseStay';
		end
	end
	
end


%% Compute summaries per run, ignoring non-response trials
summary = table();
for r = [1 2 3 4]
	inds = Ebet.Run==r;
	
	summary.(['Run' num2str(r) '_AvgRT']) = ...
		mean(Ebet.RT(inds));
	
	summary.(['Run' num2str(r) '_EarnedOverall']) = ...
		Ebet.EarnedOverall(find(inds,1,'last'));
	
	summary.(['Run' num2str(r) '_Reversals']) = ...
		sum(Ebet.RuleChange(inds));
	
	summary.(['Run' num2str(r) '_WinStay']) = ...
		sum(strcmp(Ebet.TrialType(inds),'WinStay'));
	summary.(['Run' num2str(r) '_WinSwitch']) = ...
		sum(strcmp(Ebet.TrialType(inds),'WinSwitch'));
	summary.(['Run' num2str(r) '_LoseStay']) = ...
		sum(strcmp(Ebet.TrialType(inds),'LoseStay'));
	summary.(['Run' num2str(r) '_LoseSwitch']) = ...
		sum(strcmp(Ebet.TrialType(inds),'LoseSwitch'));
	
	summary.(['Run' num2str(r) '_WinStayPct']) = ...
		100 * summary.(['Run' num2str(r) '_WinStay']) / ...
		(summary.(['Run' num2str(r) '_WinStay']) + ...
		summary.(['Run' num2str(r) '_WinSwitch']) );
	
	summary.(['Run' num2str(r) '_WinSwitchPct']) = ...
		100 * summary.(['Run' num2str(r) '_WinSwitch']) / ...
		(summary.(['Run' num2str(r) '_WinStay']) + ...
		summary.(['Run' num2str(r) '_WinSwitch']) );
	
	summary.(['Run' num2str(r) '_LoseStayPct']) = ...
		100 * summary.(['Run' num2str(r) '_LoseStay']) / ...
		(summary.(['Run' num2str(r) '_LoseStay']) + ...
		summary.(['Run' num2str(r) '_LoseSwitch']) );
	
	summary.(['Run' num2str(r) '_LoseSwitchPct']) = ...
		100 * summary.(['Run' num2str(r) '_LoseSwitch']) / ...
		(summary.(['Run' num2str(r) '_LoseStay']) + ...
		summary.(['Run' num2str(r) '_LoseSwitch']) );
	
	summary.(['Run' num2str(r) '_ProbabilisticLoss']) = ...
		sum(Ebet.ProbabilisticLoss(inds));
	summary.(['Run' num2str(r) '_SubOptimalDeckLoss']) = ...
		sum(Ebet.SubOptimalDeckLoss(inds));
	
	% But for counting non-response trials we have to look at the original
	% full dataset
	summary.(['Run' num2str(r) '_NonResponses']) = ...
		sum(strcmp(origE.TrialType(origE.Run==r),'NoResponse'));
	
end

% % Rates for combined runs 1+2, 3+4
% summary.Run12_WinStayPct = ...
% 	100 * (summary.Run1_WinStay + summary.Run2_WinStay) / ...
% 	(summary.Run1_WinStay + summary.Run2_WinStay + ...
% 	summary.Run1_WinSwitch + summary.Run2_WinSwitch);
% summary.Run12_WinSwitchPct = ...
% 	100 * (summary.Run1_WinSwitch + summary.Run2_WinSwitch) / ...
% 	(summary.Run1_WinStay + summary.Run2_WinStay + ...
% 	summary.Run1_WinSwitch + summary.Run2_WinSwitch);
% summary.Run12_LoseStayPct = ...
% 	100 * (summary.Run1_LoseStay + summary.Run2_LoseStay) / ...
% 	(summary.Run1_LoseStay + summary.Run2_LoseStay + ...
% 	summary.Run1_LoseSwitch + summary.Run2_LoseSwitch);
% summary.Run12_LoseSwitchPct = ...
% 	100 * (summary.Run1_LoseSwitch + summary.Run2_LoseSwitch) / ...
% 	(summary.Run1_LoseStay + summary.Run2_LoseStay + ...
% 	summary.Run1_LoseSwitch + summary.Run2_LoseSwitch);
%
% summary.Run34_WinStayPct = ...
% 	100 * (summary.Run3_WinStay + summary.Run4_WinStay) / ...
% 	(summary.Run3_WinStay + summary.Run4_WinStay + ...
% 	summary.Run3_WinSwitch + summary.Run4_WinSwitch);
% summary.Run34_WinSwitchPct = ...
% 	100 * (summary.Run3_WinSwitch + summary.Run4_WinSwitch) / ...
% 	(summary.Run3_WinStay + summary.Run4_WinStay + ...
% 	summary.Run3_WinSwitch + summary.Run4_WinSwitch);
% summary.Run34_LoseStayPct = ...
% 	100 * (summary.Run3_LoseStay + summary.Run4_LoseStay) / ...
% 	(summary.Run3_LoseStay + summary.Run4_LoseStay + ...
% 	summary.Run3_LoseSwitch + summary.Run4_LoseSwitch);
% summary.Run34_LoseSwitchPct = ...
% 	100 * (summary.Run3_LoseSwitch + summary.Run4_LoseSwitch) / ...
% 	(summary.Run3_LoseStay + summary.Run4_LoseStay + ...
% 	summary.Run3_LoseSwitch + summary.Run4_LoseSwitch);

% Save
summary_csv = fullfile(out_dir,'eprime_summary.csv');
writetable(summary,summary_csv);


%% Restore non-response trials
Ebet = [Ebet; origE(~keeps,:)];
Ebet = sortrows(Ebet,'Trial');


%% Save trial-by-trial data
if renumoverride == 1
	% fMRI trial times are wrong if we renumbered, so exclude them from the
	% output so later steps will fail if they try to use them
	warning('FMRI trial times excluded from output due to trial renumbering')
	report = Ebet(:,{ ...
		'Run','Play_Sample','TrialType', 'RT', ...
		'Switch', ...
		'WinSwitch','WinStay','LoseSwitch','LoseStay',...
		'ChosenColor','ChosenProb', ...
		'WinningDeck','Outcome','ProbabilisticLoss','SubOptimalDeckLoss', ...
		'Offset_fMRI','T1_TrialStart', ...
		'T2b_CardFlipOnset', ...
		'T3_FeedbackOnset', ...
		});
else
	report = Ebet(:,{ ...
		'Run','Play_Sample','TrialType', 'RT', ...
		'Switch', ...
		'WinSwitch','WinStay','LoseSwitch','LoseStay',...
		'ChosenColor','ChosenProb', ...
		'WinningDeck','Outcome','ProbabilisticLoss','SubOptimalDeckLoss', ...
		'Offset_fMRI','T1_TrialStart','T1_TrialStart_fMRIsec', ...
		'T2b_CardFlipOnset','T2b_CardFlipOnset_fMRIsec', ...
		'T3_FeedbackOnset','T3_FeedbackOnset_fMRIsec', ...
        'T4_FeedbackOffset','T4_FeedbackOffset_fMRIsec' ...
		});
end
report_csv = fullfile(out_dir,'eprime_report.csv');
writetable(report,report_csv);


