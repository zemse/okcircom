pragma circom 2.2.3;

// `r[i] <-- [...]` through a run-time index assigns one row; the reference leaves the other row zero.
template Row() {
    signal input i;
    signal input x;
    signal output r[2][2];
    r[i] <-- [x, x + 1];
}

component main = Row();
