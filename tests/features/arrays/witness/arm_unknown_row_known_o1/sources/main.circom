pragma circom 2.1.0;
template M(){ signal input a; signal output o[3]; signal w[2][3]; w[a % 2] <-- 2 > 1 ? (a > 2 ? [1, 2, 3] : [7, 8, 9]) : [4, 5, 6]; o[0] <-- w[0][0]; o[1] <-- w[1][1]; o[2] <-- w[a % 2][2]; }
component main = M();
