pragma circom 2.0.0;

include "circuits/escalarmulfix.circom";

template Main() {
    signal input e[253];
    signal output out[2];
    var base[2] = [5299619240641551281634865583518297030282874472190772894086521144482721001553, 16950150798460657717958625567821834550301663161624707787222815936182638968203];
    component mul = EscalarMulFix(253, base);
    mul.e <== e;
    out <== mul.out;
}

component main = Main();
