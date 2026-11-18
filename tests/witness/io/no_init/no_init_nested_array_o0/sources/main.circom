pragma circom 2.0.0;
template T(n) { signal input a; signal output c; var m[2][3]; var s; for (var i = 0; i < 2; i++) { for (var j = 0; j < 3; j++) { m[i][j] = i * n + j; } } s = m[1][2]; c <== a * s; }
component main = T(4);
