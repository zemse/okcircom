pragma circom 2.0.0;
template M() { signal input a; signal output b; var w[2][2] = [[1, 2], [3, 4]]; var v[2][2] = [w[a], w[0]]; b <-- v[0][1]; }
component main = M();
