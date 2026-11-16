pragma circom 2.2.0;
bus B() {
    signal a;
}
template T() {
    signal input x;
    B() b[x];
    B() c[x][x];
}
component main = T();
