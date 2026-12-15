## Qwen3.5-4B: DSP vs GPU vs CPU

| Qwen3.5-4B                              | DSP (cdsp-qwen) | GPU (MNN OpenCL) | CPU (MNN, 4 big cores) |
|-----------------------------------------|-----------------|------------------|------------------------|
| load time, s                            | 2.7             | 19.2             | 9.0                    |
| quiz: right answers                     | 26 / 32         | 30 / 32          | 29 / 32                |
| long text (584 tokens): answer right    | yes             | yes              | yes                    |
| long text (1670 tokens): answer right   | yes             | yes              | yes                    |
| prompt speed, short prompts (tok/s)     | 13.7            | 12.0             | 24.7                   |
| prompt speed, 584 tokens (tok/s)        | 13.5            | 17.9             | 24.7                   |
| prompt speed, 1670 tokens (tok/s)       | 13.0            | 33.1             | 25.0                   |
| generation speed, long answers (tok/s)  | 7.7             | 6.3              | 7.8                    |
| generation speed, short answers (tok/s) | 7.6             | 6.3              | 8.0                    |
| CPU: busy cores, average (of 8)         | 0.97            | 0.79             | 3.78                   |
| GPU: share of time above idle clock     | 0 %             | 92 %             | 0 %                    |
| hottest CPU / GPU / DSP sensor, °C      | 85 / 62 / 69    | 69 / 75 / 64     | 86 / 70 / 70           |
| lowest available memory, MB             | 2275            | 1438             | 1821                   |
| battery power, W                        | on charger      | on charger       | on charger             |
| quiz answers identical to the DSP's     | —               | 25 / 32          | 24 / 32                |
