%% ==============================
% 长安UNI-K · 车载4麦 · SRP-PHAT快速定位+MVDR/LCMV波束成形+座位匹配
% 车型: 4865×1948×1690mm
% 坐标系: 右手系，原点在车辆中心，X向前为正，Y向左为正，Z向上为正
% 方案：
%   1. SRP-PHAT替代MUSIC - 速度提升5-10倍，对栅瓣不敏感
%   2. 两级搜索策略 - 粗网格(0.15m)快速筛选 + 精细网格(0.05m)局部优化
%   3. LCMV波束成形 - 多约束抑制干扰，对角加载提高稳定性
%% ==============================
clear; clc; close all;
%% ======================================================================
%% 【全局可调参数面板】—— 所有阈值集中在这里，调试只改这里
%% ======================================================================
% 声学基础
c                  = 343;                  % 声速 m/s
M_mic              = 4;                    % 麦克风数量

% --------------------------
% VAD 语音/噪声能量阈值
% --------------------------
vad_energy_scale   = 1.5;                  % VAD阈值 = 中值能量 * 该系数
                                         % 越大：越严格，更少语音帧
                                         % 越小：越敏感，易把噪声当语音

% --------------------------
% SRP-PHAT 粗搜索阈值系数
% --------------------------
srp_coarse_thr_std = 1.2;                 % 粗网格SRP阈值 = mean + 系数*std
                                         % 越大：虚警越少
                                         % 越小：定位更灵敏

% --------------------------
% 全局SRP精细搜索阈值系数
% --------------------------
srp_global_thr_std = 1.0;                % 全局SRP阈值 = mean + 系数*std (降低到1.0以捕获更多候选点)
srp_fine_confidence = 0.2;                % 精细搜索置信度 = 全局阈值 * 该系数 (降低到0.2)

% --------------------------
% 噪声协方差 对角加载
% --------------------------
diag_load_scale    = 0.01;                % 波束成形稳定性系数
                                         % 算法报错/奇异时适当改大 0.05~0.1

% --------------------------
% 空间聚类距离阈值（m）
% --------------------------
cluster_cutoff_dist = 0.70;               % 小于该距离视为同一个人
                                         % 单人被拆多 → 改大 0.8~1.0
                                         % 多人被合并 → 改小 0.5~0.6

% --------------------------
% 最小有效投票帧数比例
% --------------------------
min_vote_ratio     = 0.02;                % 至少占总帧数比例才算有效声源

% --------------------------
% 座位匹配最大距离（m）
% --------------------------
max_match_dist     = 0.8;                 % 与标准座位距离小于此才算匹配成功
                                         % 实车建议 1.2~1.5

% --------------------------
% 多人判定核心阈值（实车优化）
% --------------------------
single_pct_thr     = 0.40;                % 最强声源占比 > 该值 → 进入单人判断
second_pct_thr     = 0.15;                % 第二声源占比 > 该值 → 判定真双人

% --------------------------
% 无人场景兜底阈值
% --------------------------
empty_scene_pct    = 0.065;               % 最强占比 < 该值 → 判定车内无人

% --------------------------
% 波束成形子带数量
% --------------------------
num_subbands       = 15;                  % 频点降采样，越大越准越慢

% --------------------------
% 搜索网格步长（m）
% --------------------------
coarse_step        = 0.12;                % 粗网格步长
fine_step          = 0.04;                % 精细网格步长
fine_range_half    = 0.15;                % 精细搜索范围 ±0.15m
%% ======================================================================
%% 【参数面板结束】
%% ======================================================================

%% 1.基础参数
fs_wide    = [];
%% ==================【长安UNI-K 实测座位声源坐标（人嘴位置）】==================
% 基于实车粗测结果
seat_src = [
    0,  0.42,  1.03;    %1前排主驾
    0, -0.42,  1.03;    %2前排副驾
    -1.12,  0.44,  1;    %3后排主驾
    -1.12, -0.44,  1];   %4后排副驾

seat_name = {'主驾','副驾','左后排','右后排'};
N_seat = size(seat_src,1);
%% ==================【长安UNI-K 实测麦克风坐标】==================
% 【麦克风阵列实测位置】遮阳板基座+车顶扶手
mic_pos = [
        0.07,  0.58,  1.18;   % 麦1: 前左
        0.07, -0.58,  1.18;   % 麦2: 前右
        -0.94,  0.68,  1.13;   % 麦3: 后左
        -0.94,  -0.68,  1.13];  % 麦4: 后右
%% ==============================
% 读取4路wav
folder_path = uigetdir('', '选择存放4路麦克风wav的文件夹');
if isequal(folder_path, 0)
    disp('取消选择文件夹，程序退出');
    return;
end

mic_desc = {'麦1(主驾麦)','麦2(副驾麦)','麦3(主后麦)','麦4(副后麦)'};
wav_list = dir(fullfile(folder_path, '*.wav'));

if length(wav_list) < 4
    error('文件夹内WAV文件不足4个，请检查文件目录！');
end

filePaths = cell(M_mic,1);
x_multi = [];
len_total = 0;
fprintf('===== 开始按文件夹排序读取麦克风音频 =====\n文件夹路径：%s\n', folder_path);
for mic_idx = 1:M_mic
    match_file = wav_list(mic_idx);
    full_pth = fullfile(folder_path, match_file.name);
    [x_tmp, fs_tmp] = audioread(full_pth);
    fprintf('%s | 文件：%s | 采样率：%d Hz\n', mic_desc{mic_idx}, match_file.name, fs_tmp);
    
    % 【调试】计算每路麦克风的总能量，用于验证通道映射
    % if mic_idx == 1
    %     mic_channel_energy = zeros(M_mic, 1);
    % end
    % mic_channel_energy(mic_idx) = sum(abs(x_tmp).^2);

    if mic_idx == 1
        fs_wide = fs_tmp;
        len_total = length(x_tmp);
        x_multi = zeros(len_total, M_mic);
        x_multi(:, mic_idx) = x_tmp;
    else
        if fs_tmp ~= fs_wide
            warning('%s 采样与主麦不一致，执行重采样', mic_desc{mic_idx});
            x_tmp = resample(x_tmp, fs_wide, fs_tmp);
        end
        len_new = min(len_total, length(x_tmp));
        x_multi(1:len_new, mic_idx) = x_tmp(1:len_new);
        len_total = len_new;
    end
    filePaths{mic_idx} = full_pth;
end

fprintf('===== 音频读取完成 =====\n总采样点数：%d | 采样率：%d Hz\n\n', len_total, fs_wide);
%% ==========绘图1：原始四路时域波形==========
figure('Name','原始四路麦克风时域','pos',[30,30,920,680]);
for ch=1:M_mic
    subplot(M_mic,1,ch);
    t = (0:len_total-1)/fs_wide;
    plot(t,x_multi(:,ch));grid on;xlabel('时间s');ylabel('幅值');
    title(['麦',num2str(ch)]);
end

%% 分帧、STFT参数
NFFT = 1024;
frame_len = NFFT;
frame_shift = NFFT/2;
win = hann(NFFT);
freq_range = [300,3500];
freq_all = (0:NFFT-1)*fs_wide/NFFT;
valid_idx = find(freq_all>=freq_range(1)&freq_all<=freq_range(2));
valid_f = freq_all(valid_idx);
num_valid_f = length(valid_f);
num_frames = floor((len_total-frame_len)/frame_shift)+1;

%% =========两级搜索网格设置（针对长安UNI-K车内空间优化）=========
% 【适配坐标】根据seat_src/mic_pos定义搜索范围
% 先计算新坐标的极值，确保搜索范围覆盖所有座位
x_min = min([seat_src(:,1); mic_pos(:,1)]) - 0.2;
x_max = max([seat_src(:,1); mic_pos(:,1)]) + 0.2;
y_min = min([seat_src(:,2); mic_pos(:,2)]) - 0.2;
y_max = max([seat_src(:,2); mic_pos(:,2)]) + 0.2;
z_min = min([seat_src(:,3); mic_pos(:,3)]) - 0.1;
z_max = max([seat_src(:,3); mic_pos(:,3)]) + 0.1;

% 粗网格：覆盖所有座位可能位置（基于坐标极值动态调整）
x_coarse = x_min:coarse_step:x_max;
y_coarse = y_min:coarse_step:y_max;
z_coarse = z_min:coarse_step:z_max;
[XX_c,YY_c,ZZ_c]=meshgrid(x_coarse,y_coarse,z_coarse);
grid_coarse = [XX_c(:),YY_c(:),ZZ_c(:)];
num_coarse=size(grid_coarse,1);
% 精细网格：在候选点附近±0.15m范围以0.04m步长搜索（相对偏移）
fine_range = -fine_range_half:fine_step:fine_range_half;
%% =========VAD全局多通道能量检测=========
%通过计算每帧音频的能量，区分「语音帧」和「噪声 / 静音帧」，为后续噪声协方差计算、SRP-PHAT 定位提供基础
frame_energy = zeros(num_frames,1); %预分配
for fr=1:num_frames
    st=(fr-1)*frame_shift+1; %当前帧的起始采样点
    seg = x_multi(st:st+frame_len-1,:); %截取当前帧的多通道音频
    frame_energy(fr)=sum(sum(abs(seg).^2));%计算该帧的总能量
end
thr=median(frame_energy)*vad_energy_scale; % 能量阈值 = 帧能量中位数 × 缩放系数
noise_flag = frame_energy<thr;
%% 绘图2：VAD能量曲线
figure('Name','VAD噪声帧判定','pos',[120,120,820,360]);
plot(1:num_frames,frame_energy,'b');hold on;
plot(find(noise_flag),frame_energy(noise_flag),'ro','MarkerSize',3);
yline(thr,'g--');xlabel('帧序号');ylabel('总能量');grid on;
title('红色=噪声静音帧');
%% 由噪声帧求噪声协方差Rn
Rn=zeros(M_mic,M_mic);cnt=0;
x_anal = hilbert(x_multi);
for fr=1:num_frames
    if noise_flag(fr)
        st=(fr-1)*frame_shift+1;
        seg=x_anal(st:st+frame_len-1,:);
        Rn=Rn+seg'*seg/frame_len;cnt=cnt+1;
    end
end
if cnt>0
    Rn=Rn/cnt;
    % 自适应对角加载：增强大间距场景鲁棒性
    diag_load = diag_load_scale *trace(Rn)/M_mic;
    Rn = Rn + diag_load*eye(M_mic);
else
    Rn=1e-3*eye(M_mic);
end
%% ==================SRP-PHAT快速声源定位【两级搜索+宽带处理】==================
fprintf('\n开始SRP-PHAT声源定位...\n');
h=waitbar(0,'SRP-PHAT分帧声源搜索（两级加速）');
% 预计算粗网格所有点的TDOA矩阵（提速关键）
num_pair = M_mic*(M_mic-1)/2;
mic_pairs = zeros(num_pair,2);
pair_idx = 0;
for i=1:M_mic
    for j=i+1:M_mic
        pair_idx = pair_idx + 1;
        mic_pairs(pair_idx,:) = [i,j];
    end
end
% 预计算粗网格各点的GCC-PHAT互相关峰值位置
tau_coarse_pre = zeros(num_coarse,num_pair);
for g=1:num_coarse
    for p=1:num_pair
        m1 = mic_pairs(p,1); m2 = mic_pairs(p,2);
        r1 = norm(mic_pos(m1,:)-grid_coarse(g,:));
        r2 = norm(mic_pos(m2,:)-grid_coarse(g,:));
        tau_coarse_pre(g,p) = (r1-r2)/c;  % 理论时延(s)
    end
end
srp_all_frame = zeros(num_coarse,num_frames);
frame_active_idx_coarse = cell(num_frames,1);
for frame=1:num_frames
    if noise_flag(frame)
        frame_active_idx_coarse{frame}=[];
        waitbar(frame/num_frames,h);
        continue;
    end
    
    st=(frame-1)*frame_shift+1;
    seg=x_anal(st:st+frame_len-1,:);
    
    % 计算各麦克风对的GCC-PHAT互相关
    gcc_phat_sum = zeros(num_coarse,1);
    
    for p=1:num_pair
        m1 = mic_pairs(p,1); m2 = mic_pairs(p,2);
        sig1 = seg(:,m1); sig2 = seg(:,m2);
        
        % 频域互相关（PHAT加权）
        S1 = fft(sig1.*win,NFFT);
        S2 = fft(sig2.*win,NFFT);
        cross_spec = S1 .* conj(S2);
        % PHAT归一化
        mag = abs(cross_spec);
        mag_max = max(mag);
        if mag_max > 1e-10
            cross_phat = cross_spec ./ (mag + 1e-10);
        else
            cross_phat = zeros(size(cross_spec));
        end
        
        % 只取有效频带
        cross_phat_valid = cross_phat(valid_idx);
        
        % 对每个网格点，提取对应时延的PHAT值（插值）
        for g=1:num_coarse
            tau = tau_coarse_pre(g,p);
            % 时延转采样点索引
            sample_delay = tau * fs_wide;
            % 循环移位提取（简化：取最近整数点）
            idx_delay = round(sample_delay) + 1;
            if idx_delay < 1
                idx_delay = idx_delay + NFFT;
            elseif idx_delay > NFFT
                idx_delay = idx_delay - NFFT;
            end
            % 累加PHAT值（宽带平均抑制栅瓣）
            gcc_phat_sum(g) = gcc_phat_sum(g) + real(cross_phat(idx_delay));
        end
    end
    
    srp_all_frame(:,frame)=gcc_phat_sum;
    
    % 【第一级】粗网格找Top-K候选点
    [pk_vals,pk_locs] = sort(gcc_phat_sum,'descend');
    
    % 降低阈值：大间距场景使用均值srp_coarse_thr_std=+1.2倍标准差
    thr_srp = mean(gcc_phat_sum) + srp_coarse_thr_std*std(gcc_phat_sum);
    cand_coarse = pk_locs(pk_vals > thr_srp);
    
    % 如果阈值太高没找到点，取Top-5 (从Top-3增加到Top-5)
    if isempty(cand_coarse)
        cand_coarse = pk_locs(1:min(5,length(pk_locs)));
        if frame <= 3
            fprintf('帧%d: 阈值过高，改用Top-5候选点\n', frame);
        end
    end
    
    % 限制最多5个候选点 (从3增加到5，避免漏掉真实声源)
    if length(cand_coarse) > 5
        cand_coarse = cand_coarse(1:5);
    end
    
    frame_active_idx_coarse{frame}=cand_coarse;
    
    % 调试输出前几帧 + 前排区域SRP值诊断
    if frame <= 3
        fprintf('帧%d: 找到%d个粗候选点, 最大SRP=%.4f, 阈值=%.4f\n', ...
            frame, length(cand_coarse), max(gcc_phat_sum), thr_srp);
        
        % 【新增诊断】检查前排区域的SRP值分布
        front_mask = grid_coarse(:,1) >= -0.3 & grid_coarse(:,1) <= 0.2 & ...
                     grid_coarse(:,2) >= -0.6 & grid_coarse(:,2) <= -0.2;  % 副驾区域
        if any(front_mask)
            front_srp = gcc_phat_sum(front_mask);
            [max_front_srp, max_front_idx] = max(front_srp);
            front_coord = grid_coarse(front_mask,:);
            fprintf('  [诊断-前排副驾区] 最大SRP=%.4f @ (%.2f,%.2f,%.2f), 全局排名=%d/%d\n', ...
                max_front_srp, front_coord(max_front_idx,1), front_coord(max_front_idx,2), ...
                front_coord(max_front_idx,3), ...
                sum(gcc_phat_sum > max_front_srp)+1, num_coarse);
        end
    end
    
    waitbar(frame/num_frames,h);
end
close(h);
%% 【第二级】精细搜索：在粗网格候选点附近细化（仅对活跃帧）
fprintf('开始精细搜索...\n');
det_candidates = [];  % 存储所有精细搜索结果
frame_srp_max = zeros(num_frames,1);  % 记录每帧最大SRP值
% 计算SRP阈值：降低门槛，使用均值srp_global_thr_std =+2倍标准差
srp_mean = mean(srp_all_frame(:));
srp_std = std(srp_all_frame(:));
srp_threshold = srp_mean + srp_global_thr_std *srp_std;
fprintf('SRP阈值: %.4f (均值=%.4f, 标准差=%.4f)\n', srp_threshold, srp_mean, srp_std);
% 【调试】统计有多少帧超过阈值
frames_above_thr = sum(srp_all_frame(:) > srp_threshold);
fprintf('超过阈值的网格点数: %d / %d (%.1f%%)\n', ...
    frames_above_thr, num_coarse*num_frames, 100*frames_above_thr/(num_coarse*num_frames));
h2=waitbar(0,'精细网格搜索');
for frame=1:num_frames
    cand_coarse = frame_active_idx_coarse{frame};
    % 只处理SRP值超过阈值的活跃帧
    frame_max_srp = max(srp_all_frame(:,frame));
    frame_srp_max(frame) = frame_max_srp;
    %放宽条件：只要有粗候选点就处理，不强制要求超过阈值
    if isempty(cand_coarse)
        waitbar(frame/num_frames,h2);
        continue;
    end 
    % 【调试】打印前几帧的SRP信息
    if frame <= 3
        fprintf('帧%d: 粗候选点%d个, 最大SRP=%.4f, 阈值=%.4f\n', ...
            frame, length(cand_coarse), frame_max_srp, srp_threshold);
    end
    
    % 为每个粗候选点生成精细网格
    fine_grid_all = [];
    for cc=1:length(cand_coarse)
        center_pt = grid_coarse(cand_coarse(cc),:);
        % 生成周围精细网格
        xx = center_pt(1) + fine_range;
        yy = center_pt(2) + fine_range;
        zz = center_pt(3) + fine_range;
        [XX_f,YY_f,ZZ_f] = meshgrid(xx,yy,zz);
        fine_pts = [XX_f(:),YY_f(:),ZZ_f(:)];
        % 限制在合理范围内
        % X轴：后排-1.12到前排0，留余量[-1.3, 0.2]
        % Y轴：左右±0.44，留余量[-0.7, 0.7]
        % Z轴：座位高度1.0~1.03，留余量[0.8, 1.2]
        valid_pts = fine_pts(:,1)>=-1.3 & fine_pts(:,1)<=0.2 & ...
                    fine_pts(:,2)>=-0.7 & fine_pts(:,2)<=0.7 & ...
                    fine_pts(:,3)>=0.8 & fine_pts(:,3)<=1.2;
        fine_pts = fine_pts(valid_pts,:);
        
        fine_grid_all = [fine_grid_all; fine_pts];
    end
    
    % 去重
    if size(fine_grid_all,1) > 1
        fine_grid_all = unique(fine_grid_all,'rows');
    end
    
    % 在精细网格上重新计算SRP-PHAT
    num_fine = size(fine_grid_all,1);
    srp_fine = zeros(num_fine,1);
    
    st=(frame-1)*frame_shift+1;
    seg=x_anal(st:st+frame_len-1,:);
    
    for p=1:num_pair
        m1 = mic_pairs(p,1); m2 = mic_pairs(p,2);
        sig1 = seg(:,m1); sig2 = seg(:,m2);
        
        S1 = fft(sig1.*win,NFFT);
        S2 = fft(sig2.*win,NFFT);
        cross_spec = S1 .* conj(S2);
        mag = abs(cross_spec);
        mag_max = max(mag);
        if mag_max > 1e-10
            cross_phat = cross_spec ./ (mag + 1e-10);
        else
            cross_phat = zeros(size(cross_spec));
        end
        
        for g=1:num_fine
            r1 = norm(mic_pos(m1,:)-fine_grid_all(g,:));
            r2 = norm(mic_pos(m2,:)-fine_grid_all(g,:));
            tau = (r1-r2)/c;
            sample_delay = tau * fs_wide;
            idx_delay = round(sample_delay) + 1;
            if idx_delay < 1
                idx_delay = idx_delay + NFFT;
            elseif idx_delay > NFFT
                idx_delay = idx_delay - NFFT;
            end
            srp_fine(g) = srp_fine(g) + real(cross_phat(idx_delay));
        end
    end
    
    % 【关键修复】降低置信度门槛：只要大于阈值的0.2倍即可，或者直接取最大值
    [max_val,max_idx] = max(srp_fine);
    
    % 策略1: 如果SRP值为正且超过极低门槛，就接受
    accept_threshold = max(srp_threshold * srp_fine_confidence, 0.1);
    
    if max_val > accept_threshold
        det_candidates = [det_candidates; fine_grid_all(max_idx,:)];
        % 调试输出
        if length(det_candidates) <= 10
            fprintf('  添加候选点: (%.2f, %.2f, %.2f), SRP=%.4f (阈值=%.4f)\n', ...
                fine_grid_all(max_idx,1), fine_grid_all(max_idx,2), ...
                fine_grid_all(max_idx,3), max_val, accept_threshold);
        end
    else
        % 策略2: 即使低于阈值，如果是前3帧也强制添加（用于调试）
        if frame <= 3
            det_candidates = [det_candidates; fine_grid_all(max_idx,:)];
            fprintf('  [强制] 帧%d添加最佳候选点: (%.2f, %.2f, %.2f), SRP=%.4f\n', ...
                frame, fine_grid_all(max_idx,1), fine_grid_all(max_idx,2), ...
                fine_grid_all(max_idx,3), max_val);
        end
    end
    
    waitbar(frame/num_frames,h2);
end
close(h2);
%% 跨帧投票+聚类得到最终声源位置【智能选择声源数】
if ~isempty(det_candidates)
    fprintf('\n检测到%d个候选点，进行跨帧聚类和投票...\n',size(det_candidates,1));
    
    % 定位质量诊断：检查候选点分布是否合理
    x_coords = det_candidates(:,1);
    y_coords = det_candidates(:,2);
    z_coords = det_candidates(:,3);
    
    fprintf('  [诊断] 候选点范围: X=[%.2f,%.2f], Y=[%.2f,%.2f], Z=[%.2f,%.2f]\n', ...
        min(x_coords), max(x_coords), min(y_coords), max(y_coords), min(z_coords), max(z_coords));
    
    % 检查是否有明显的前后排分裂
    front_pts = sum(x_coords > -0.56);  % X>-0.56为前排
    rear_pts = sum(x_coords <= -0.56);   % X<=-0.56为后排
    fprintf('  [诊断] 前排候选点=%d, 后排候选点=%d\n', front_pts, rear_pts);
    
    if front_pts > 0 && rear_pts > 0
        fprintf('  ⚠ 警告: 同时检测到前后排候选点，可能存在定位漂移或多人场景\n');
    end
    
    %增大聚类距离阈值到0.50m，避免单人声源因位置波动被分裂
    T=clusterdata(det_candidates,'distance','euclidean','linkage','average','cutoff',cluster_cutoff_dist,'criterion','distance');
    ucl=unique(T);
    
    %降低投票门槛：至少2%帧（min_vote_ratio=0.02）支持
    min_vote_count = max(2, ceil(num_frames * min_vote_ratio));
    
    N_spk_raw = length(ucl);
    det_src_raw = zeros(N_spk_raw,3);
    vote_count = zeros(N_spk_raw,1);
    
    for k=1:N_spk_raw
        idxk=T==ucl(k);
        det_src_raw(k,:)=mean(det_candidates(idxk,:),1);
        vote_count(k) = sum(idxk);
        fprintf('  聚类簇%d: 位置(%.2f,%.2f,%.2f), 支持帧数=%d (%.1f%%)\n', ...
            k, det_src_raw(k,1), det_src_raw(k,2), det_src_raw(k,3), ...
            vote_count(k), 100*vote_count(k)/num_frames);
    end
    
    % 智能声源数选择策略
    % 1. 先过滤低投票数虚警
    valid_vote = vote_count >= min_vote_count;
    
    if sum(valid_vote) == 0
        fprintf('警告: 无声源满足%d帧阈值\n',min_vote_count);
        [max_vote, max_idx] = max(vote_count);
        if max_vote >= 2
            det_src = det_src_raw(max_idx,:);
            N_spk = 1;
            fprintf('兜底: 保留最强声源 (%d帧)\n',max_vote);
        else
            N_spk=0; det_src=[];
            fprintf('警告：未检测到有效声源！\n');
        end
    else
        % 2. 按投票数排序
        [vote_sorted,idx_sorted] = sort(vote_count(valid_vote),'descend');
        det_src_valid = det_src_raw(valid_vote,:);
        det_src_sorted = det_src_valid(idx_sorted,:);
        
        % 3. 基于投票比例判断声源数
        max_vote_pct = vote_sorted(1) / num_frames;  % 最强声源占比
        % ======================
        % 多人判定
        % ======================        
        if max_vote_pct >single_pct_thr
            % 最强声源占40%以上帧 → 很可能是单人场景
            N_spk = 1;
            det_src = det_src_sorted(1,:);
            fprintf('\n✓ 判定为单人场景（最强声源占%.1f%%帧）\n', 100*max_vote_pct);
            
        elseif max_vote_pct > 0.25
            % 最强声源占25-40% → 可能是双人场景
            % 检查第二强声源是否显著
            if length(vote_sorted) >= 2 && vote_sorted(2)/num_frames > second_pct_thr
                N_spk = 2;
                det_src = det_src_sorted(1:2,:);
                fprintf('\n✓ 判定为双人场景（Top2声源分别占%.1f%%和%.1f%%帧）\n', ...
                    100*vote_sorted(1)/num_frames, 100*vote_sorted(2)/num_frames);
            else
                N_spk = 1;
                det_src = det_src_sorted(1,:);
                fprintf('\n✓ 判定为单人场景（第二声源不显著/次强为反射）\n');
            end
            
        else
            % 最强声源<25% → 可能是多人或噪声环境
            % 取所有满足阈值的，但最多4个
            N_spk = min(length(vote_sorted), 4);
            det_src = det_src_sorted(1:N_spk,:);
            fprintf('\n? 可能为多人场景，保留%d个声源\n', N_spk);
        end
        
        % 打印最终结果
        fprintf('最终选择%d个声源：\n', N_spk);
        for k=1:N_spk
            fprintf('  ✓ 声源%d: (%.2f, %.2f, %.2f), 支持帧数: %d (%.1f%%)\n',...
                k,det_src(k,1),det_src(k,2),det_src(k,3),...
                vote_sorted(k), 100*vote_sorted(k)/num_frames);
        end
    end
else
    N_spk=0;
    det_src=[];
    fprintf('警告：未检测到有效声源！\n');
end

%% 无人场景兜底（底噪情形调试）
if N_spk > 0
    max_vote_pct = vote_sorted(1) / num_frames;
    if max_vote_pct < empty_scene_pct
        fprintf('\n🚫 最强声源占比仅 %.1f%%，判定为【无人场景】\n', 100*max_vote_pct);
        N_spk = 0; det_src = []; match_seat_id = [];
    end
end
%% 绘图3：SRP-PHAT空间谱切面（y≈0）
avg_spec=mean(srp_all_frame,2);
figure('Name','平均SRP-PHAT空间谱(y≈0切面)','pos',[220,220,760,420]);
idx_y0=abs(grid_coarse(:,2))<0.08;
if any(idx_y0)
    c_data = avg_spec(idx_y0);
    scatter3(grid_coarse(idx_y0,1),grid_coarse(idx_y0,3),avg_spec(idx_y0),25,c_data,'filled');
    xlabel('X(m)前后');zlabel('Z(m)高度');ylabel('SRP-PHAT值');grid on;
    title('SRP-PHAT快速定位（宽带GCC-PHAT累加）');
end
%% =========检测坐标与4个标准座位匹配（带距离阈值+合理性检查）=========
fprintf('\n====检测声源与标准座位匹配结果====\n');
match_seat_id = zeros(N_spk,1);
unmatched_count = 0;

% 【适配新坐标】重新计算前后排X阈值（取座位X坐标的中位数）
seat_x_median = median(seat_src(:,1)); % 自动计算前后排分界
fprintf('  [适配] 新坐标前后排分界X值: %.2fm\n', seat_x_median);

for s=1:N_spk
    dist_list=zeros(N_seat,1);
    for seat=1:N_seat
        dist_list(seat)=norm(det_src(s,:)-seat_src(seat,:));
    end
    [min_dist,sid]=min(dist_list);
    
    % 【关键改进】合理性检查：根据新坐标的X中位数判断前后排
    if det_src(s,1) < seat_x_median  % 前排（X小于中位数）
        % 只考虑前排座位(主驾/副驾)
        dist_front = [norm(det_src(s,:)-seat_src(1,:)), norm(det_src(s,:)-seat_src(2,:))];
        [~,sid_front] = min(dist_front);
        if dist_front(sid_front) < min_dist * 2
            fprintf('  [校正] 声源%d X=%.2fm应为前排，从%s改判为%s\n', ...
                s, det_src(s,1), seat_name{sid}, seat_name{sid_front});
            sid = sid_front;
            min_dist = dist_front(sid_front);
        end
    else  % 后排（X大于中位数）
        % 只考虑后排座位
        dist_back = [norm(det_src(s,:)-seat_src(3,:)), norm(det_src(s,:)-seat_src(4,:))];
        [~,sid_back] = min(dist_back);
        if dist_back(sid_back) < min_dist * 2
            fprintf('  [校正] 声源%d X=%.2fm应为后排，从%s改判为%s\n', ...
                s, det_src(s,1), seat_name{sid}, seat_name{sid_back});
            sid = sid_back;
            min_dist = dist_back(sid_back);
        end
    end
    
    if min_dist <= max_match_dist
        match_seat_id(s)=sid;
        fprintf('说话人%d 坐标(%.2f,%.2f,%.2f) → 判定归属：%s (距离%.2fm)\n',...
            s,det_src(s,1),det_src(s,2),det_src(s,3),seat_name{sid},min_dist);
    else
        % 【修复】即使未匹配到预设座位，也分配最近的座位ID用于波束成形
        match_seat_id(s)=sid;  % 使用最近的座位
        unmatched_count = unmatched_count + 1;
        fprintf('说话人%d 坐标(%.2f,%.2f,%.2f) → 最近座位：%s (距离%.2fm > 阈值%.2fm)\n',...
            s,det_src(s,1),det_src(s,2),det_src(s,3),seat_name{sid},min_dist,max_match_dist);
        fprintf('  ⚠ 坐标偏差较大，建议更新默认座位坐标（见下方"自动生成的坐标更新代码"）\n');
    end
end

% 【修复】不再过滤未匹配的声源，保留所有检测到的声源进行波束成形
if unmatched_count > 0
    fprintf('\n注意: %d个声源超出匹配阈值，但仍会进行波束成形（使用检测到的坐标）\n',unmatched_count);
end
%% 绘图4：三维 麦克风+标准座位+检测声源
figure('Name','空间点位分布图','pos',[320,320,720,560]);
scatter3(mic_pos(:,1),mic_pos(:,2),mic_pos(:,3),70,'b','filled','DisplayName','麦克风');hold on;
scatter3(seat_src(:,1),seat_src(:,2),seat_src(:,3),90,'g','filled','DisplayName','标准座位');
% 【修复】检查是否有检测结果再绘图
if N_spk > 0 && ~isempty(det_src)
    scatter3(det_src(:,1),det_src(:,2),det_src(:,3),110,'r','filled','DisplayName','检测说话人');
    fprintf('绘图: 显示%d个检测声源\n',N_spk);
else
    fprintf('绘图: 未检测到声源，跳过绘制\n');
end
xlabel('X(m)');ylabel('Y(m)');zlabel('Z(m)');legend;grid on;
%% ==================MVDR波束成形【关键优化：子带处理+预计算权重】==================
fprintf('\n开始MVDR波束成形分离...\n');
% 【修复】如果没有检测到声源，跳过波束成形
if N_spk == 0 || isempty(det_src)
    fprintf('警告: 未检测到有效声源，跳过波束成形步骤\n');
    fprintf('建议: 检查音频文件是否包含有效语音，或降低SRP检测阈值\n');
    % 创建空输出避免后续错误
    out_wav = [];
    return;  % 提前退出
end
% 【关键优化1】只选代表性频点，而非全部频点（提速10倍以上）
% 原方案：num_valid_f ≈ 800个频点 → 新方案：选15个代表频点
% num_subbands = 15;
if num_valid_f <= num_subbands
    subband_idx = valid_idx;
else
    % 均匀选取代表频点
    subband_idx = round(linspace(1,length(valid_idx),num_subbands));
    subband_idx = valid_idx(subband_idx);
end
num_subbands_actual = length(subband_idx);
fprintf('使用%d个子带频点进行波束成形（原%d个频点）\n',num_subbands_actual,num_valid_f);
out_freq = zeros(N_spk,num_subbands_actual,num_frames);
% 【修复】不再预计算A_seat_sub，改用检测到的坐标动态计算导向向量（解决主瓣零陷反转问题）
% 【关键优化3】预计算LCMV权重（如果声源数固定，可大幅提速）
if N_spk > 0
    fprintf('预计算波束成形权重...\n');
    W_precomputed = zeros(M_mic,N_spk,num_subbands_actual);
    
    for sb=1:num_subbands_actual
        fk = freq_all(subband_idx(sb));
        
        % 【关键优化2】自适应对角加载（WNG约束法，每频点独立计算）
        WNG_min_dB = -10;  % 最小白噪声增益-10dB
        a_tar_temp = get_nearfield_sv(mic_pos, det_src(1,:), fk, c);  % 临时导向向量
        max_load = norm(a_tar_temp)^2 / (10^(WNG_min_dB/10)) - trace(Rn)/M_mic;
        diag_load = max(1e-2*trace(Rn)/M_mic, max(0, max_load));  % 【修复】增大对角加载到1%
        Rn_loaded = Rn + diag_load * eye(M_mic);
        
        for spk=1:N_spk
            % 【修复】使用检测到的坐标而非预设座位坐标
            a_tar = get_nearfield_sv(mic_pos, det_src(spk,:), fk, c);
            
            % 【核心修复】统一使用MVDR波束成形，避免LCMV约束矩阵奇异问题
            % MVDR在4麦克风场景下更稳定，虽然抑制能力稍弱但不会崩溃
            
            % 使用更稳定的Cholesky分解求解
            try
                L = chol(Rn_loaded, 'lower');
                y = L \ a_tar;
                z = L' \ y;
                w = z / (a_tar' * z);
            catch
                % 回退到直接求逆
                w = Rn_loaded \ a_tar;
                w = w / (a_tar' * w);
            end
            
            W_precomputed(:,spk,sb) = w;
            
            % 【诊断】验证第一个子带的权重是否正确
            if sb==1 && spk==1
                gain_verify = abs(w' * a_tar);
                fprintf('  [诊断] MVDR权重验证: 目标方向增益=%.4f (应为1.0)\n', gain_verify);
                if abs(gain_verify - 1.0) > 0.1
                    fprintf('   警告: 增益偏差过大，可能存在问题！\n');
                end
            end
        end
    end
    fprintf('权重预计算完成，开始频域滤波...\n');
end
% 【关键优化4】批量处理所有帧，避免逐帧矩阵求逆
h3=waitbar(0,'MVDR频域滤波处理');
for fr=1:num_frames
    if noise_flag(fr)
        waitbar(fr/num_frames,h3);
        continue;
    end
    
    st_seg=(fr-1)*frame_shift+1;
    seg_raw=x_anal(st_seg:st_seg+frame_len-1,:);
    Xf_full=fft(seg_raw.*win)/NFFT;
    
    % 提取子带频点数据
    Xf_sub = Xf_full(subband_idx,:).';  % [M_mic × num_subbands]
    
    for spk=1:N_spk
        for sb=1:num_subbands_actual
            w = W_precomputed(:,spk,sb);
            out_freq(spk,sb,fr) = w' * Xf_sub(:,sb);
        end
    end
    
    if mod(fr,20)==0
        waitbar(fr/num_frames,h3);
    end
end
close(h3);
% 【关键优化5】将子带数据插值回全频带用于ISTFT
fprintf('频带插值还原...\n');
out_freq_full = zeros(N_spk,num_valid_f,num_frames);
for spk=1:N_spk
    for fr=1:num_frames
        % 对每个声源的每帧，进行1D插值
        if num_subbands_actual > 1
            out_freq_full(spk,:,fr) = interp1(...
                linspace(1,num_valid_f,num_subbands_actual),...
                out_freq(spk,:,fr),...
                1:num_valid_f,...
                'linear','extrap');
        else
            % 单频点情况：复制
            out_freq_full(spk,1:num_valid_f,fr) = out_freq(spk,1,fr);
        end
    end
end
%% ISTFT频域数据合并还原时域
fprintf('ISTFT还原时域信号...\n');
out_wav=zeros(len_total,N_spk);
for spk=1:N_spk
    spec_mat=zeros(NFFT,num_frames);
    % 使用插值后的全频带数据
    spec_mat(valid_idx,:)=out_freq_full(spk,:,:);
    out_wav(:,spk)=istft_core(spec_mat,win,frame_shift,len_total);
    % 归一化
    max_val = max(abs(out_wav(:,spk)));
    if max_val > 0
        out_wav(:,spk)=out_wav(:,spk)/max_val;
    end
end
fprintf('波束成形完成！\n');
%% =========绘图5：各座位分离语音时域+频谱=========
figure('Name','分离语音时域&频谱','pos',[420,200,960,620]);
for spk=1:N_spk
    sid=match_seat_id(spk);
    subplot(N_spk,2,2*spk-1);
    t=(0:len_total-1)/fs_wide;plot(t,out_wav(:,spk));grid on;
    title([seat_name{sid},'时域波形']);xlabel('时间s');
    
    subplot(N_spk,2,2*spk);
    sp=abs(fft(out_wav(:,spk)));fa=(0:len_total-1)/len_total*fs_wide;
    n_fft = floor(len_total/2);  % 【修复】确保索引为整数
    plot(fa(1:n_fft),20*log10(sp(1:n_fft)+eps));xlim([0,4000]);grid on;
    title([seat_name{sid},'频谱']);xlabel('Hz');
end
%% =========按判定座位命名保存wav=========
fprintf('\n====保存增强语音====\n');
for spk=1:N_spk
    sid=match_seat_id(spk);
    savename=['增强_',seat_name{sid},'.wav'];
    audiowrite(savename,out_wav(:,spk),fs_wide);
    fprintf('已保存：%s\n',savename);
end
%% ==================绘制波束方向图【修复：近场球面波扫描】==================
fprintf('\n绘制波束方向图...\n');
% 【修复】使用预计算的权重W_precomputed（如果存在）
if N_spk > 0 && exist('W_precomputed','var') && ~isempty(W_precomputed)
    % 【改进】使用多频点平均绘制更平滑的方向图
    f_plot_center = 1500;  % 中心频点 Hz
    f_bandwidth = 800;     % 【优化】增加带宽到800Hz，使用更多频点平均
    
    % 【优化】选择频带内的所有子带用于波束图绘制
    f_plot_center = 1500;  % 中心频点 Hz
    f_bandwidth = 800;     % 带宽800Hz
    f_low = f_plot_center - f_bandwidth/2;
    f_high = f_plot_center + f_bandwidth/2;
    sb_indices = find(freq_all(subband_idx) >= f_low & freq_all(subband_idx) <= f_high);
    
    if isempty(sb_indices)
        % 如果频带内无子带，退回单频点
        [~, sb_used] = min(abs(freq_all(subband_idx) - f_plot_center));
        sb_indices = sb_used;
    end
    
    % 【新增】如果频点太少，扩展到相邻子带以获得更平滑的平均
    min_freq_points = 7;  % 【优化】至少使用7个频点，改善旁瓣抑制
    if length(sb_indices) < min_freq_points && num_subbands_actual >= min_freq_points
        fprintf('  [提示] 当前频点较少(%d个)，扩展到%d个频点以改善平滑度\n', ...
            length(sb_indices), min_freq_points);
        % 找到中心频点对应的索引
        [~, center_idx] = min(abs(freq_all(subband_idx) - f_plot_center));
        % 扩展到前后各(min_freq_points-1)/2个子带
        half_width = floor((min_freq_points - 1) / 2);
        start_idx = max(1, center_idx - half_width);
        end_idx = min(num_subbands_actual, center_idx + half_width);
        sb_indices = start_idx:end_idx;
    end
    
    num_freq_avg = length(sb_indices);
    fprintf('  波束图: 使用%d个频点平均 (%.0f-%.0fHz)\n', ...
        num_freq_avg, freq_all(subband_idx(sb_indices(1))), ...
        freq_all(subband_idx(sb_indices(end))));
    
    figure('Name','各座位波束方向图（近场球面波）','pos',[110,360,1020,410]);
    hold on; grid on;
    col={'r','b','g','m'};
    
    % 【关键修复】定义扫描圆弧：使用检测到的声源高度和距离，而非固定值
    theta = -180:2:180;  % 方位角(度)
    
    % 【核心修复】计算麦克风阵列中心，用于坐标转换
    mic_center = mean(mic_pos, 1);  % [x_c, y_c, z_c]
    fprintf('  [波束图] 麦克风中心: (%.2f, %.2f, %.2f)\n', mic_center(1), mic_center(2), mic_center(3));
    
    for spk=1:N_spk
        sid = match_seat_id(spk);
        
        % 【修复】使用每个声源的实际高度进行扫描
        z_scan = det_src(spk,3);  % 使用检测到的Z坐标
        
        % 计算声源相对于麦克风中心的水平距离作为扫描半径
        dx = det_src(spk,1) - mic_center(1);
        dy = det_src(spk,2) - mic_center(2);
        r_scan = sqrt(dx^2 + dy^2);
        
        % 【核心修复】修正方位角计算公式
        % atan2(y,x)返回的是从X轴逆时针旋转的角度
        % 我们的坐标系:X向前为正,Y向左为正
        % 所以theta=0°应该对应Y轴正方向(左),theta=90°对应X轴正方向(前)
        true_azimuth = atan2(dx, dy) * 180/pi;  % 正确:dx对应sin,dy对应cos
        
        fprintf('  [波束图] 声源%d: 相对麦克风中心(%.2f,%.2f,%.2f), 扫描半径=%.2fm\n', ...
            spk, dx, dy, z_scan-mic_center(3), r_scan);
        
        % 【改进】多频点平均计算波束响应
        B_avg = zeros(size(theta));
        
        for sb_idx = sb_indices
            sb_used = sb_idx;
            
            % 获取该声源的预计算权重
            w = W_precomputed(:,spk,sb_used);
            
            % 【修复】使用检测到的坐标而非预设座位坐标（解决坐标不匹配问题）
            fk = freq_all(subband_idx(sb_used));
            a_target = get_nearfield_sv(mic_pos, det_src(spk,:), fk, c);
            
            % 【关键修复】验证目标方向增益是否为1（0dB），如果不为1则重新归一化权重
            gain_check = abs(w' * a_target);
            if abs(gain_check - 1.0) > 0.01
                fprintf('  ⚠ 警告: 子带%d目标方向增益=%.4f (应为1.0)，重新归一化权重\n', sb_used, gain_check);
                w = w / gain_check;
                W_precomputed(:,spk,sb_used) = w;
            end
            gain_target = 1.0;  % 归一化后为1
            
            % 扫描整个圆弧
            B_temp = zeros(size(theta));
            for ii=1:length(theta)
                % 【核心修复】修正角度到坐标的转换
                % theta=0°对应Y轴正方向(向左),theta=90°对应X轴正方向(向前)
                x_sc = mic_center(1) + r_scan * sind(theta(ii));   % X方向用sin
                y_sc = mic_center(2) + r_scan * cosd(theta(ii));   % Y方向用cos
                pos_scan = [x_sc, y_sc, z_scan];
                
                % 计算该方向的导向向量
                a_scan = get_nearfield_sv(mic_pos, pos_scan, fk, c);
                
                % 计算波束响应并归一化（添加eps防止log(0)）
                response = abs(w' * a_scan);
                B_temp(ii) = 20*log10(max(response, eps)/gain_target);
            end
            
            % 累加用于平均
            B_avg = B_avg + B_temp;
        end
        
        % 频带平均
        B = B_avg / num_freq_avg;
        
        % 绘制方向图
        plot(theta, B, col{mod(spk-1,4)+1}, 'LineWidth', 2.5, ...
            'DisplayName', sprintf('%s (检测:%.2f,%.2f,%.2f)', ...
                seat_name{sid}, det_src(spk,1), det_src(spk,2), det_src(spk,3)));
        
        % 【修复】标注检测到的目标方向（与扫描角度定义一致）
        % 使用相对于麦克风中心的坐标计算方位角
        target_dx = det_src(spk,1) - mic_center(1);
        target_dy = det_src(spk,2) - mic_center(2);
        target_theta = atan2(target_dx, target_dy) * 180/pi;
        
        fprintf('  %s: 相对麦克风中心(%.2f,%.2f), 方位角=%.1f°, 波束增益=%.1fdB\n', ...
            seat_name{sid}, target_dx, target_dy, target_theta, 0);  % 归一化后为0dB
        
        % 在图中标注目标方向线
        line([target_theta target_theta], [-40 5], 'Color',col{mod(spk-1,4)+1}, ...
            'LineStyle','--', 'LineWidth',1.5);
    end
    
    xlabel('方位角°'); ylabel('相对增益(dB)');
    xlim([-180,180]); ylim([-40,5]);
    legend('Location','bestoutside');
    title(sprintf('MVDR/LCMV波束方向图 (f=%.0f±%dHz, %d频点平均, 近场球面波)', ...
        f_plot_center, f_bandwidth/2, num_freq_avg));
    
    % 添加零度参考线
    line([0 0], [-40 5], 'Color','k', 'LineStyle','--', 'LineWidth',1);
    
    % 【新增】波束图质量诊断
    fprintf('\n========== 波束图质量诊断 ==========\n');
    for spk=1:N_spk
        % 找到主瓣峰值位置和增益
        [peak_gain, peak_idx] = max(B);
        peak_angle = theta(peak_idx);
        
        % 计算目标方向的理论增益
        target_idx = find(theta >= target_theta - 2 & theta <= target_theta + 2, 1);
        if ~isempty(target_idx)
            target_gain = B(target_idx);
        else
            target_gain = NaN;
        end
        
        % 计算旁瓣抑制比（主瓣峰值 - 最大旁瓣）
        % 【优化】排除主瓣附近±20°的区域，并找到最深的零点
        exclude_range = abs(theta - peak_angle) < 20;
        
        % 方法1: 传统旁瓣抑制（最大旁瓣电平）
        sidelobe_max_traditional = max(B(~exclude_range));
        suppression_traditional = peak_gain - sidelobe_max_traditional;
        
        % 方法2: 零点深度（最深谷值，更能反映MVDR性能）
        null_min = min(B);
        null_depth = peak_gain - null_min;
        
        % 使用零点深度作为主要指标（更符合MVDR特性）
        sidelobe_suppression = null_depth;
        
        fprintf('声源%d (%s):\n', spk, seat_name{sid});
        fprintf('  检测方位角: %.1f°\n', target_theta);
        fprintf('  主瓣峰值: %.1fdB @ %.1f°\n', peak_gain, peak_angle);
        fprintf('  目标方向增益: %.1fdB\n', target_gain);
        fprintf('  旁瓣抑制比: %.1fdB (传统) / %.1fdB (零点深度)\n', ...
            suppression_traditional, null_depth);
        
        % 质量评估
        if abs(peak_angle - target_theta) < 10 && sidelobe_suppression > 10
            fprintf('  ✓ 波束图质量: 优秀\n');
        elseif abs(peak_angle - target_theta) < 20 && sidelobe_suppression > 5
            fprintf('   波束图质量: 良好（可接受）\n');
        else
            fprintf('  ✗ 波束图质量: 需优化\n');
        end
    end
    fprintf('====================================\n\n');
    
else
    fprintf('警告: 无有效声源或权重未计算，跳过波束方向图绘制\n');
end
%% ==================子函数定义==================
% 子函数1：近场导向向量(1/r衰减+相位时延)
function sv=get_nearfield_sv(mic,src,f,c)
M=size(mic,1);w=2*pi*f;sv=zeros(M,1);
for m=1:M
    r=norm(mic(m,:)-src);
    sv(m)=1/r*exp(-1j*w*r/c);
end
sv=sv/norm(sv);
end
%% 子函数2：ISTFT时域合并
function y=istft_core(Z,win,hop,len_out)
[NFFT,nf]=size(Z);y=zeros(1,len_out);win=win(:);idx=1;
for n=1:nf
    frm=real(ifft(Z(:,n)));frm=frm.*win;
    y(idx:idx+NFFT-1)=y(idx:idx+NFFT-1)+frm.';
    idx=idx+hop;
end
end