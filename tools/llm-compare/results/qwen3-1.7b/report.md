## Qwen3-1.7B: DSP vs GPU vs CPU

| Qwen3-1.7B                              | DSP (cdsp-qwen) | GPU (MNN OpenCL) | CPU (MNN, 4 big cores) |
|-----------------------------------------|-----------------|------------------|------------------------|
| load time, s                            | 2.3             | 9.1              | 5.5                    |
| quiz: right answers                     | 30 / 32         | 29 / 32          | 27 / 32                |
| long text (573 tokens): answer right    | yes             | yes              | yes                    |
| long text (1638 tokens): answer right   | yes             | yes              | yes                    |
| prompt speed, short prompts (tok/s)     | 46.6            | 37.0             | 73.4                   |
| prompt speed, 573 tokens (tok/s)        | 36.3            | 50.6             | 73.7                   |
| prompt speed, 1638 tokens (tok/s)       | 27.2            | 53.0             | 72.9                   |
| generation speed, long answers (tok/s)  | 20.1            | 11.9             | 19.1                   |
| generation speed, short answers (tok/s) | 20.7            | 12.1             | 19.4                   |
| CPU: busy cores, average (of 8)         | 1.09            | 0.81             | 3.90                   |
| GPU: share of time above idle clock     | 0 %             | 94 %             | 0 %                    |
| hottest CPU / GPU / DSP sensor, °C      | 79 / 56 / 63    | 58 / 65 / 55     | 87 / 67 / 68           |
| lowest available memory, MB             | 3172            | 2763             | 3081                   |
| battery power, W                        | on charger      | on charger       | on charger             |
| quiz answers identical to the DSP's     | —               | 7 / 32           | 7 / 32                 |
