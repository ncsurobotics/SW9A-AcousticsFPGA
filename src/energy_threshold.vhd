library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;

entity energy_threshold is
  generic (
    G_DATA_WIDTH       : positive := 16;        -- Data width of one channel (real data only)
    G_CHANNEL_COUNT    : positive := 6;         -- No. of channels
    G_WINDOW_LENGTH    : positive := 128;       -- Number of entries to 
    G_TRANSFORM_LENGTH : positive := 256;       -- No. of samples to send to bartlett
    G_ENERGY_THRESHOLD : natural  := 123685000; -- Threshold above which is considered ping signal. Currently margin of 15mV
    G_COOLDOWN_CYCLES  : positive := 40000000   -- Delay before checking threshold after passsing to bartlett
  );
  port (
    clk     : in std_logic;
    reset_n : in std_logic; -- asynchronous

    -- XADC data
    s_axis_tdata  : in std_logic_vector((G_CHANNEL_COUNT * G_DATA_WIDTH * 2) - 1 downto 0);
    s_axis_tvalid : in std_logic;
    s_axis_tready : out std_logic;

    -- To bartlett datapath
    m_axis_tdata  : out std_logic_vector((G_CHANNEL_COUNT * G_DATA_WIDTH * 2) - 1 downto 0);
    m_axis_tvalid : out std_logic;
    m_axis_tready : in std_logic
  );
end entity energy_threshold;

-- There is a +0.5V offset in the data coming from XADC, with a conservative drift estimate of 10mV from tolerances etc.
-- The data from XADC is unsigned, and Bartlett datapath expects signed/2's complement. Also the offset needs to be removed when
-- calculating energy. So sign bit of data from XADC is flipped

-- Only lower-most channel in the packed data is used for calculating energy
-- The risk is if that channel fails, system will be unusable

-- I am assuming the XFFT that the data goes to will accept 256 samples before becoming busy
-- So the m_axis_tready is not checked except during cooldown period

-- XADC can't accept backpressure, so s_axis_tready is always high. Some samples may be dropped in edge cases (pipeline delay
-- before S_PASS), but those situations are fine

-- Maybe energy threshold can be something in the register map that can be programmed by software

architecture rtl of energy_threshold is
  constant C_WINDOW_WIDTH : natural := integer(ceil(log2(real(G_WINDOW_LENGTH))));
  constant C_ENERGY_WIDTH : natural := (2 * G_DATA_WIDTH) + C_WINDOW_WIDTH;

  type state_t is (
    S_RESET, -- Feed 0s to reset the window and total
    S_CHECK, -- Check for total energy above threshold
    S_PASS,  -- Pass TRANSFORM_SIZE samples to bartlett
    S_WAIT   -- Cooldown period
  );
  signal state : state_t;

  signal shared_counter : natural range 0 to (G_COOLDOWN_CYCLES - 1); -- Counters for reset, pass, cooldown

  signal window_shift       : std_logic := '0';
  signal energy_add_en_pipe : std_logic := '0'; -- pipeline register between window_shift and the energy_add_en
  signal energy_add_en      : std_logic := '0'; -- add next value to energy_total

  signal single_ch_real_data : signed(G_DATA_WIDTH - 1 downto 0); -- Real part of first channel

  type window_reg_array_t is array(0 to (G_WINDOW_LENGTH - 2)) of signed(G_DATA_WIDTH - 1 downto 0);
  signal window_reg   : window_reg_array_t := (others => (others => '0')); -- Infers to shift registers probably
  signal window_first : signed(G_DATA_WIDTH - 1 downto 0);
  signal window_out   : signed(G_DATA_WIDTH - 1 downto 0);

  signal sum           : signed(G_DATA_WIDTH downto 0)       := (others => '0');
  signal diff          : signed(G_DATA_WIDTH downto 0)       := (others => '0');
  signal energy_addend : signed((2 * G_DATA_WIDTH) downto 0) := (others => '0');  -- Next value to add to energy_total
  signal energy_total  : signed(C_ENERGY_WIDTH - 1 downto 0) := (others => '0');

  signal m_axis_tvalid_r : std_logic := '0';
begin

  -- CONTROL LOGIC --
  p_state : process (clk, reset_n) begin
    if reset_n = '0' then
      state <= S_RESET;
    elsif rising_edge(clk) then
      case state is
        when S_RESET =>
          if shared_counter = G_WINDOW_LENGTH + 1 then
            state <= S_CHECK;
          end if;

        when S_CHECK =>
          if energy_total >= G_ENERGY_THRESHOLD then
            state <= S_PASS;
          end if;

        when S_PASS =>
          if shared_counter = G_TRANSFORM_LENGTH - 1 and s_axis_tvalid = '1' then
            state <= S_WAIT;
          end if;

        when S_WAIT =>
          if shared_counter = G_COOLDOWN_CYCLES - 1 and m_axis_tready = '1' then
            state <= S_CHECK;
          end if;
      end case;
    end if;
  end process;

  p_shift_ctrl : process (clk) begin
    if rising_edge(clk) then
      if state = S_RESET then
        if shared_counter /= G_WINDOW_LENGTH + 1 then
          window_shift <= '1';
        else
          window_shift <= '0';
        end if;
      else
        window_shift <= s_axis_tvalid;
      end if;

      energy_add_en_pipe <= window_shift;
      energy_add_en      <= energy_add_en_pipe;
    end if;
  end process;

  s_axis_tready <= '1'; -- XADC can't have backpressure

  m_axis_tvalid <= m_axis_tvalid_r;
  p_tvalid : process (clk, reset_n) begin
    if reset_n = '0' then
      m_axis_tvalid_r <= '0';
    elsif rising_edge(clk) then
      if state = S_PASS then
        m_axis_tvalid_r <= s_axis_tvalid;
      else
        m_axis_tvalid_r <= '0';
      end if;
    end if;
  end process;

  -- DATAPATH --
  single_ch_real_data <= signed((not s_axis_tdata(G_DATA_WIDTH - 1)) & s_axis_tdata(G_DATA_WIDTH - 2 downto 0));

  p_shared_cnt : process (clk, reset_n) begin
    if reset_n = '0' then
      shared_counter <= 0;
    elsif rising_edge(clk) then
      case state is
        when S_RESET =>
          shared_counter <= shared_counter + 1;
        when S_PASS =>
          if s_axis_tvalid = '1' then
            if shared_counter = G_TRANSFORM_LENGTH - 1 then
              shared_counter <= 0;
            else
              shared_counter <= shared_counter + 1;
            end if;
          end if;

        when S_WAIT =>
          if shared_counter /= G_COOLDOWN_CYCLES - 1 then
            shared_counter <= shared_counter + 1;
          end if;

        when others =>
          shared_counter <= 0;
      end case;
    end if;
  end process p_shared_cnt;

  -- Multiplier
  -- Computes square of value entering window subtracted with square of value exiting window
  -- Uses the formula (A+B)*(A-B)
  p_mult : process (clk) begin
    if rising_edge(clk) then
      sum           <= window_first + window_out;
      diff          <= window_first - window_out;
      energy_addend <= resize(sum * diff, energy_addend'length);
    end if;
  end process;

  p_energy : process (clk)
  begin
    if rising_edge(clk) then
      if energy_add_en = '1' then
        energy_total <= energy_total + energy_addend;
      end if;
    end if;
  end process;

  p_shift_reg : process (clk)
  begin
    if rising_edge(clk) then
      if window_shift = '1' then
        window_reg <= window_first & window_reg(0 to G_WINDOW_LENGTH - 3);
        window_out <= window_reg(G_WINDOW_LENGTH - 2);
      end if;
    end if;
  end process p_shift_reg;

  p_window_first : process (clk, reset_n) begin
    if reset_n = '0' then
      window_first <= (others => '0');
    elsif rising_edge(clk) then
      if state = S_RESET then
        window_first <= (others => '0');
      else
        window_first <= single_ch_real_data;
      end if;
    end if;
  end process p_window_first;

  -- Real part is passed through unchanged
  -- Instead of passing the imaginary part from the previous module, since imaginary part is always 0, 
  -- set it to 0 directly here so the logic in the previous module is inferred away and removed
  p_out_tdata : process (clk) begin
    if rising_edge(clk) then
      for i in 0 to G_CHANNEL_COUNT - 1 loop
        m_axis_tdata((2 * i + 1) * G_DATA_WIDTH - 2 downto 2 * i * G_DATA_WIDTH)       <= s_axis_tdata((2 * i + 1) * G_DATA_WIDTH - 2 downto 2 * i * G_DATA_WIDTH); -- Real part
        m_axis_tdata((2 * i + 1) * G_DATA_WIDTH - 1)                                   <= not s_axis_tdata((2 * i + 1) * G_DATA_WIDTH - 1);                         -- Real MSB flipped
        m_axis_tdata((2 * i + 2) * G_DATA_WIDTH - 1 downto (2 * i + 1) * G_DATA_WIDTH) <= (others => '0');                                                          -- Imaginary part
      end loop;
    end if;
  end process p_out_tdata;

end architecture;